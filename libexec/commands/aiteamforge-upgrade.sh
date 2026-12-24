#!/bin/bash
# aiteamforge-upgrade.sh
# Upgrade aiteamforge components and framework
# Updates formula, templates, LCARS UI, and skills

set -eo pipefail

# Get framework location
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBEXEC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Source shared libraries
source "${LIBEXEC_DIR}/lib/common.sh"
source "${LIBEXEC_DIR}/lib/config.sh"
source "${LIBEXEC_DIR}/lib/constants.sh"
# XACA-1240: atomic (temp+mv) installer for scripts that may be executing right now.
# shellcheck disable=SC1091  # LIBEXEC_DIR resolved at runtime
source "${LIBEXEC_DIR}/lib/atomic-write.sh"
# XACA-0611: imgcat provisioning helper (must come after common.sh — uses info/warning/error)
source "${LIBEXEC_DIR}/lib/imgcat-provision.sh"
# XACA-0734: shared LaunchAgent vocabulary — the agent→template map, the mandatory
# set, the opt-out sentinel helpers, and _render_launchagent_template (which used to
# live in THIS file). Sourced by doctor.sh too; see lib/launchagents.sh for why the
# renderer moved out (it was about to become a fourth copy).
# Must come after common.sh (print_* helpers) and constants.sh (KANBAN_BACKUP_INTERVAL_DEFAULT).
source "${LIBEXEC_DIR}/lib/launchagents.sh"
# XACA-1225-001: kb-msg client Node dependency (libsodium-wrappers) installer,
# shared verbatim with install-shell.sh (fresh installs) — see
# libexec/lib/msg-client-deps.sh for the sourcing on that side and the full
# root-cause writeup.
source "${LIBEXEC_DIR}/lib/msg-client-deps.sh"
# XACA-1443-001: DORMANT Fleet CI Pool bundle placement, shared verbatim with
# install-shell.sh (fresh installs). Files only -- see lib/ci-runner-bundle.sh.
source "${LIBEXEC_DIR}/lib/ci-runner-bundle.sh"
# XACA-1394-005: power-guard bundle placement + stale-root-payload notice, shared
# verbatim with install-shell.sh. Files and text only -- see lib/power-guard-bundle.sh.
source "${LIBEXEC_DIR}/lib/power-guard-bundle.sh"
# XACA-1402-011: opt-in iMessage relay bundle placement + stale-running-copy notice,
# shared verbatim with install-shell.sh. Files and text only -- see lib/imessage-relay-bundle.sh.
source "${LIBEXEC_DIR}/lib/imessage-relay-bundle.sh"
# XACA-0730: aiteamforge-env.sh renderer, shared verbatim with install-shell.sh
# (install_env_loader). Consumed by update_env_loader. Defines one function only.
source "${LIBEXEC_DIR}/lib/env-loader.sh"
# XACA-0931: shared nested-project persona deploy-target enumerator — the
# SAME enumerator aiteamforge-persona-parity-check.sh's S3 surface uses
# (XACA-0931-003), so the upgrade-path fixer and the drift detector can never
# disagree about what counts as a target. See lib/persona-targets.sh header.
source "${LIBEXEC_DIR}/lib/persona-targets.sh"

# XACA-1070 (subitems 004-006): mandatory-fleet-team backfill support.
# Guarded exactly like aiteamforge-doctor.sh's identical source line — a
# missing file degrades update_mandatory_teams() to a single warning rather
# than aborting the whole upgrade under this script's `set -eo pipefail`.
# shellcheck source=../lib/mandatory-teams.sh
[ -f "${LIBEXEC_DIR}/lib/mandatory-teams.sh" ] && source "${LIBEXEC_DIR}/lib/mandatory-teams.sh" 2>/dev/null || true
# aiteamforge-paths.sh: provides aiteamforge_team_kanban_dir(), the on-disk
# provisioned-evidence check update_mandatory_teams() uses in place of
# atf_team_provisioned() (see that function's own header comment below for
# why the two cannot share a check). Not sourced by anything else in this
# file today; double-source-guarded, so safe even if that changes later.
# shellcheck source=../lib/aiteamforge-paths.sh
[ -f "${LIBEXEC_DIR}/lib/aiteamforge-paths.sh" ] && source "${LIBEXEC_DIR}/lib/aiteamforge-paths.sh" 2>/dev/null || true

# XACA-1624-004: managed-policy status — the SAME lib both doctors source. Guarded like the
# libs above; if absent the summary says "cannot determine", never a pass.
_UPGRADE_MANAGED_POLICY_LIB_OK=false
if [ -f "${LIBEXEC_DIR}/lib/managed-policy-status.sh" ]; then
  # shellcheck source=../lib/managed-policy-status.sh
  source "${LIBEXEC_DIR}/lib/managed-policy-status.sh" 2>/dev/null && _UPGRADE_MANAGED_POLICY_LIB_OK=true
fi

# XACA-1918: retired-persona manifest reader + prune (canonical in dev-team
# tap-src/libexec/lib/, mirrored here). Guarded: a release that does not ship it
# yet makes prune_retired_persona_files() a one-line skip, never an abort.
_UPGRADE_RETIRED_PERSONA_LIB_OK=false
if [ -f "${LIBEXEC_DIR}/lib/retired-persona-files.sh" ]; then
  # shellcheck source=../lib/retired-persona-files.sh
  source "${LIBEXEC_DIR}/lib/retired-persona-files.sh" 2>/dev/null && _UPGRADE_RETIRED_PERSONA_LIB_OK=true
fi

# Version — read from VERSION file (single source of truth)
_find_version() { for p in "${LIBEXEC_DIR}/../VERSION" "${LIBEXEC_DIR}/../../VERSION"; do [ -f "$p" ] && cat "$p" | tr -d '[:space:]' && return; done; echo "unknown"; }
VERSION="$(_find_version)"

# Options
DRY_RUN=false
FORCE=false
NON_INTERACTIVE=false  # XACA-0571: auto-answer 'yes' to all prompts; for cron / auto-upgrade

# XACA-0702: upgrade-outcome state. check_brew_updates() sets this true when the
# brew step is the install method but the installed version did NOT advance —
# either because the tap is refused (untrusted) or because `brew upgrade` ran but
# the post-upgrade version equals the pre-upgrade version. The final summary block
# reads it: on true we print a LOUD boxed failure + remediation and exit 1, instead
# of the old unconditional "upgraded successfully!" + exit 0. Default false so a
# box with no brew install (or already-current) still reports success normally.
UPGRADE_BREW_FAILED=false
# XACA-1781: WHY the brew step failed, so the final box names the real cause instead
# of one generic "UNTRUSTED tap" paragraph. One of: tap-refused,
# caller-upgrade-did-not-advance, brew-upgrade-did-not-advance,
# brew-upgrade-exit-nonzero. Empty = not recorded (the box then says "unknown").
UPGRADE_BREW_FAILED_REASON=""
# Whether aiteamforge is installed via Homebrew (decides version-stamp source and
# whether the no-advance check applies at all). Resolved in check_brew_updates().
UPGRADE_VIA_BREW=false
# XACA-1935: true once THIS process has run `brew upgrade aiteamforge`. The formula's bin
# stub pins AITEAMFORGE_HOME to the VERSIONED keg (Cellar/aiteamforge/<old>/libexec),
# which brew cleanup removes; _reexec_new_keg_upgrade then hands off to the new keg.
UPGRADE_BREW_RAN_IN_PROCESS=false
# Real installed brew version AFTER the brew step (parsed from `brew list --versions`).
# Used to stamp .installed-version accurately so doctor/status drift detection is
# not fooled into thinking the box advanced when brew never did.
UPGRADE_BREW_VERSION=""

# XACA-0931-002: deferred-warning state for deploy_team_personas_to_projects().
# Per-target deploy failures are NON-FATAL and the step never aborts the
# upgrade (XACA-0931-001 §3.7) — but a failed/uninspectable target must not
# be swallowed by an unqualified "upgraded successfully!" at the end of the
# run (XACA-1028 precedent: a nightly LaunchAgent log reading SUCCESS over a
# real failure is exactly the bug class this guards against). The final
# summary block reads these; the upgrade's exit status is NOT affected by
# them — escalating to a non-zero exit here would recreate XACA-1028's
# cascade in the opposite direction.
UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS=false
UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY=""

# Usage
usage() {
  cat <<EOF
AITeamForge Upgrade v${VERSION}
Update aiteamforge components to latest version

Usage: aiteamforge upgrade [options]

Options:
  --dry-run         Show what would be updated without making changes
  --force           Force upgrade even if up to date
  --non-interactive Auto-answer 'yes' to all prompts (for cron / auto-upgrade); runs
                    'brew upgrade aiteamforge' itself unless the caller set
                    AITEAMFORGE_BREW_UPGRADE_DONE=1 (it already ran it)
  -v, --version     Show version
  -h, --help        Show this help

What Gets Updated:
  • Homebrew formula (if newer version available)
  • Template files (re-processed with current config)
  • LCARS UI files (updated from framework)
  • Kanban hooks (Python lifecycle hooks, e.g. aiteamforge_paths.py)
  • Helper scripts (board-check, restore-helper, backup, kb-cr)
  • Team launch scripts (per-team startup/shutdown + station scripts)
  • Shell aliases and helpers (re-sourced)
  • Environment loader (share/aiteamforge-env.sh, refreshed if stale)
  • Skills (symlinks verified or re-copied)
  • LaunchAgents (updated if changed)

What Gets Preserved:
  • User customizations in config files
  • Kanban board data and backups
  • Team configurations
  • secrets.env and credentials

Examples:
  aiteamforge upgrade               # Upgrade to latest version
  aiteamforge upgrade --dry-run     # Preview changes
  aiteamforge upgrade --force       # Re-install even if current

When this command runs 'brew upgrade aiteamforge' itself and the version advances,
it hands off to the NEW version's upgrade (same options) for the refresh, because
brew removes the old version this process was started from. If the new version
cannot be found, or the framework directory is missing, the upgrade fails (exit 1)
instead of reporting success with nothing refreshed.

Exit Codes:
  0 - Upgrade successful or already up to date
  1 - Upgrade failed
EOF
}

# XACA-1935: keep the original argv. The loop below shifts it away, and a hand-off to
# the new keg after an in-process `brew upgrade` (_reexec_new_keg_upgrade) must re-run
# the exact same command.
_UPGRADE_ORIG_ARGS=("$@")

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    --non-interactive|--yes|-y)
      NON_INTERACTIVE=true
      shift
      ;;
    -v|--version)
      echo "AITeamForge Upgrade v${VERSION}"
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

# Check if configured
if ! is_configured; then
  print_error "Dev-team not configured"
  echo "Run: aiteamforge setup"
  exit 1
fi

# Get directories
FRAMEWORK_DIR=$(get_framework_dir)
WORKING_DIR=$(get_working_dir)
CURRENT_VERSION=$(get_installed_version)

# Banner. XACA-1935: a hand-off child (AITEAMFORGE_UPGRADE_REEXEC=1) does not clear, so
# the parent's brew output stays on screen above it.
[[ -t 1 ]] && [ "${AITEAMFORGE_UPGRADE_REEXEC:-}" != "1" ] && clear
print_header "AITEAMFORGE UPGRADE"

echo "Current version: ${CURRENT_VERSION:-unknown}"
echo "Framework: ${FRAMEWORK_DIR}"
echo "Working: ${WORKING_DIR}"
echo ""

if [ "$DRY_RUN" = true ]; then
  print_warning "DRY RUN MODE - No changes will be made"
  echo ""
fi

# XACA-0702: parse the installed version token out of `brew list --versions`.
# Output shape is "aiteamforge 0.15.0" (formula name + one-or-more version tokens);
# we want the LAST whitespace-delimited field (the version). Returns empty string
# when the formula is not installed via brew or brew is absent — callers treat an
# empty pre/post pair as "comparison not possible" and skip the no-advance gate.
# set -eo pipefail safe: the whole pipeline is captured by the caller with `|| true`.
_brew_installed_version() {
  command -v brew >/dev/null 2>&1 || { echo ""; return 0; }
  local line
  line="$(brew list --versions aiteamforge 2>/dev/null || true)"
  [ -n "$line" ] || { echo ""; return 0; }
  # Last field = newest installed version token.
  echo "${line##* }"
}

# Check for Homebrew formula updates
# XACA-1781: the brew-upgrade step + pre/post no-advance check, shared by the
# interactive "yes" path and the --non-interactive no-caller-marker path so the
# two can never drift. $1 = installed version BEFORE the upgrade ("" = unknown).
# Sets UPGRADE_BREW_VERSION, and on a no-advance UPGRADE_BREW_FAILED(+_REASON).
_run_brew_upgrade_checked() {
  local pre_version="${1:-}"
  local brew_exit_nonzero=false
  # XACA-1781 (PR #1312 review): the version-pin sentinel is honoured only by the
  # unattended auto-upgrade job (dev-team scripts/auto-upgrade.sh, same
  # ${AITEAMFORGE_DIR:-$HOME/aiteamforge}/version-pin path). This explicit run goes
  # past it — say so instead of silently overriding the hold.
  local _pin_file="${WORKING_DIR:-$(get_working_dir)}/version-pin" _pin=""
  if [ -f "$_pin_file" ]; then
    _pin="$(head -n 1 "$_pin_file" 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  if [ -n "$_pin" ]; then
    print_warning "version-pin is set (${_pin}, ${_pin_file}). The pin holds only the unattended auto-upgrade job; this explicit upgrade goes past it."
  fi
  # XACA-0702: never let a non-zero brew exit kill the script before we can
  # report it. Capture the outcome, then compare pre/post installed versions.
  # XACA-1935: brew may now have removed the keg this process runs from.
  UPGRADE_BREW_RAN_IN_PROCESS=true
  if brew upgrade aiteamforge; then
    print_success "Formula upgraded"
  else
    brew_exit_nonzero=true
    print_warning "brew upgrade aiteamforge exited non-zero"
  fi
  local post_version=""
  post_version="$(_brew_installed_version || true)"
  UPGRADE_BREW_VERSION="${post_version:-$UPGRADE_BREW_VERSION}"
  # No-advance detection: a brew upgrade that left the installed version
  # unchanged means the box is stuck (refused tap, pinned, etc.). Only flag
  # when we have BOTH a pre and post token to compare (empty = can't tell).
  if [ -n "$pre_version" ] && [ -n "$post_version" ] && [ "$pre_version" = "$post_version" ]; then
    print_warning "Installed brew version did not advance (still ${post_version})."
    UPGRADE_BREW_FAILED=true
    if [ "$brew_exit_nonzero" = true ]; then
      UPGRADE_BREW_FAILED_REASON="brew-upgrade-exit-nonzero"
    else
      UPGRADE_BREW_FAILED_REASON="brew-upgrade-did-not-advance"
    fi
  fi
}

check_brew_updates() {
  print_section "Checking for Updates"

  if ! command -v brew &>/dev/null; then
    print_warning "Homebrew not found, skipping formula check"
    return
  fi

  print_info "Checking Homebrew formula..."

  # Check if aiteamforge is installed via Homebrew
  if ! brew list aiteamforge &>/dev/null; then
    print_warning "aiteamforge not installed via Homebrew"
    return
  fi

  # From here on we KNOW brew is the install method — record it so the final
  # summary stamps the real brew version and applies the no-advance gate.
  UPGRADE_VIA_BREW=true

  # XACA-0702: snapshot the installed version BEFORE any brew mutation so we can
  # detect a stuck box afterwards. Captured into a var first (never inline in a
  # comparison) to stay safe under set -eo pipefail.
  local pre_version=""
  pre_version="$(_brew_installed_version || true)"
  UPGRADE_BREW_VERSION="$pre_version"   # provisional; refreshed post-upgrade below

  # XACA-0676: trust the tap BEFORE any brew load. On a Homebrew with the
  # tap-trust gate active ($HOMEBREW_REQUIRE_TAP_TRUST), an untrusted tap makes
  # `brew outdated` return empty and the formula refuse to load — which would
  # otherwise fall through to a false "Homebrew formula is up to date". Idempotent.
  if ! ensure_tap_trusted; then
    print_warning "Could not run 'brew trust --tap $(_aitf_tap_name)' (older Homebrew without trust gate?) — continuing"
  fi

  # If the formula is STILL refused after trusting, warn LOUDLY and bail —
  # never report success while stuck on the old version.
  # XACA-0702: also record the failure so the FINAL summary fails loudly + exit 1,
  # instead of falling through to "upgraded successfully!". The early return here
  # short-circuits the rest of check_brew_updates (no point probing `brew outdated`
  # on a formula brew refuses to load).
  if tap_load_refused; then
    print_warning "═══════════════════════════════════════════════════════════════"
    print_warning "Homebrew is REFUSING to load the aiteamforge formula (UNTRUSTED TAP)."
    print_warning "Upgrades are BLOCKED — your box will stay on the OLD version."
    print_warning "Remediation:  brew trust --tap $(_aitf_tap_name)"
    print_warning "═══════════════════════════════════════════════════════════════"
    UPGRADE_BREW_FAILED=true
    UPGRADE_BREW_FAILED_REASON="tap-refused"
    return
  fi

  # XACA-1854: fetch the tap BEFORE probing `brew outdated`. `brew outdated` reads the
  # local tap checkout and never auto-updates it, so a tag pushed since the last fetch
  # was invisible: the run reported "Homebrew formula is up to date" and "Upgrade
  # Complete" while the box stayed on the old version (seen on ai-sol in the
  # 0.21.25 -> 0.21.26 rollout). Skipped under --dry-run (changes nothing) and under the
  # caller marker: auto-upgrade.sh runs `brew update` itself (its Step 3) before
  # `brew upgrade`, and cellar-watch-trigger.sh fires only after brew already installed
  # a keg. A failed fetch WARNS and continues on the cached index, matching
  # auto-upgrade.sh Step 3; the no-advance checks still catch a box that stays behind.
  if [ "$DRY_RUN" = true ]; then
    print_info "Would run: brew update (dry run; probing the cached tap index)"
  elif [ "${AITEAMFORGE_BREW_UPGRADE_DONE:-}" = "1" ]; then
    print_info "Skipping brew update (AITEAMFORGE_BREW_UPGRADE_DONE=1: the caller already fetched and upgraded)"
  else
    print_info "Fetching the tap (brew update)..."
    if ! brew update; then
      print_warning "brew update failed — checking against a possibly stale formula index"
    fi
  fi

  # Check for updates. XACA-0702 fix: `brew outdated <formula>` exits 0 when the
  # formula is UP-TO-DATE and 1 when it is OUTDATED (verified on Homebrew 6.x),
  # and prints the formula name to stdout ONLY when outdated. The exit code is the
  # OPPOSITE of "is outdated" — gating on it directly (the prior
  # `if brew outdated ...; then outdated_before=true`) was INVERTED: a genuinely
  # outdated box was classified up-to-date (false success) and a current box was
  # classified outdated. Detect via STDOUT PRESENCE instead, which is direction-
  # unambiguous. `|| true` keeps the captured non-zero (outdated) exit from
  # tripping set -e on the assignment.
  local outdated_before=false
  local _outdated_probe=""
  _outdated_probe="$(brew outdated aiteamforge 2>/dev/null || true)"
  if [ -n "$_outdated_probe" ]; then
    outdated_before=true
  fi

  if [ "$outdated_before" = true ]; then
    local available_version
    available_version=$(brew info aiteamforge --json 2>/dev/null | jq -r '.[0].versions.stable' 2>/dev/null || true)
    print_warning "Update available: ${available_version:-unknown}"

    if [ "$DRY_RUN" = false ]; then
      # XACA-0571 / XACA-1781: under --non-interactive the brew step is skipped ONLY
      # when the caller says it already ran `brew upgrade aiteamforge` — the
      # auto-upgrade LaunchAgent sets AITEAMFORGE_BREW_UPGRADE_DONE=1 right before
      # invoking this command, so re-running it would be redundant. Any other
      # --non-interactive caller (a human, ssh, CI) has run nothing: auto-answer the
      # prompt "yes" (its default is y) and upgrade here. Before XACA-1781 the skip
      # was unconditional, so a remote `aiteamforge upgrade --non-interactive` never
      # upgraded brew and then blamed an untrusted tap for it.
      if [ "$NON_INTERACTIVE" = true ]; then
        if [ "${AITEAMFORGE_BREW_UPGRADE_DONE:-}" = "1" ]; then
          print_info "Skipping brew upgrade (--non-interactive; AITEAMFORGE_BREW_UPGRADE_DONE=1: the caller already ran it)"
          # XACA-0702: the caller ran `brew upgrade` BEFORE us, so the pre-snapshot
          # already reflects whatever brew did. We cannot bracket its brew step here
          # — instead detect a stuck box by re-probing `brew outdated`. A non-empty
          # stdout means STILL outdated (exit code is inverted; see the detection
          # note above). If outdated, brew never advanced → fail loudly.
          local _still_outdated=""
          _still_outdated="$(brew outdated aiteamforge 2>/dev/null || true)"
          if [ -n "$_still_outdated" ]; then
            print_warning "Formula is STILL outdated after the caller's brew upgrade — brew did not advance."
            UPGRADE_BREW_FAILED=true
            UPGRADE_BREW_FAILED_REASON="caller-upgrade-did-not-advance"
          fi
        else
          print_info "--non-interactive: no caller marker (AITEAMFORGE_BREW_UPGRADE_DONE); running brew upgrade aiteamforge"
          print_info "Upgrading via Homebrew..."
          _run_brew_upgrade_checked "$pre_version"
        fi
      elif prompt_yes_no "Upgrade Homebrew formula?" "y"; then
        print_info "Upgrading via Homebrew..."
        _run_brew_upgrade_checked "$pre_version"
      fi
    else
      echo "Would upgrade: brew upgrade aiteamforge"
    fi
  else
    print_success "Homebrew formula is up to date"
  fi
}

# Update templates
# ─────────────────────────────────────────────────────────────────────────────
# Shared template render core (PR #836 [Review]).
#
# update_templates and update_shell_helpers had independently grown the same
# ~40-line sequence: substitute three placeholders, validate the render is
# line-for-line with its source, compare by content, install by atomic rename.
# That duplication was not a style problem -- it is what let the two sites
# diverge on INSTALL MODE. One reasoned carefully about `mv` replacing the inode
# and picked an explicit 755; the copy asserted a flat 644 across a set that
# includes a rendered credentials file and 8 shell scripts (of 17 shipped
# templates total: 8 `*.sh`, 4 launchd plists, 2 CLAUDE.md renders, 2 JSON,
# and the credentials file -- see the count at the mode-preserve comment
# below), because the reasoning lived in a comment rather than in shared code.
#
# The mode is therefore a REQUIRED ARGUMENT of the install helper: each call
# site states its answer instead of re-deriving one.
# ─────────────────────────────────────────────────────────────────────────────

# Escape a value for safe use as the REPLACEMENT half of `s|...|<repl>|g`.
# Order matters: backslashes first, or the escapes added below get re-escaped.
# Without this, a `|` in any substituted value terminates the expression, and a
# bare `&` silently expands to the entire match.
_aitf_sed_repl_escape() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//|/\\|}"
  v="${v//&/\\&}"
  printf '%s' "$v"
}

# Render <src> into a VALIDATED temp file. Echoes the temp path on success.
#   $1 src        template to render
#   $2 target     the file this render is destined for
#   $3 placement  "sibling" (default) creates the temp beside $2 so the eventual
#                 mv is an atomic same-filesystem rename -- a cross-filesystem
#                 mv degrades to copy+unlink and reopens the torn-write window
#                 (XACA-1095). "tmpdir" is for callers that will NEVER install
#                 (DRY_RUN), so a dry run does not write into a live directory.
# Returns 0 ok | 1 could not create temp | 2 render invalid | 3 unsafe value.
_aitf_render_template() {
  local src="$1" target="$2" placement="${3:-sibling}"
  local tmp="" _v

  # Fail CLOSED on a value that cannot be expressed in a one-line `s|...|g`.
  # A newline in a substituted value would silently truncate the expression.
  for _v in "${WORKING_DIR}" "${SHARED_DEV_ROOT:-/Users/Shared/Development}" "${ORG_NAME:-}"; do
    case "$_v" in
      *"
"*) return 3 ;;
    esac
  done

  if [ "$placement" = "tmpdir" ]; then
    tmp="$(mktemp "${TMPDIR:-/tmp}/aitf-render.XXXXXX" 2>/dev/null)" || tmp=""
  else
    tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || tmp=""
  fi
  [ -n "$tmp" ] || return 1

  local _wd _sdr _org
  _wd="$(_aitf_sed_repl_escape "${WORKING_DIR}")"
  _sdr="$(_aitf_sed_repl_escape "${SHARED_DEV_ROOT:-/Users/Shared/Development}")"
  _org="$(_aitf_sed_repl_escape "${ORG_NAME:-}")"

  if ! sed -e "s|{{AITEAMFORGE_DIR}}|${_wd}|g" \
           -e "s|{{SHARED_DEV_ROOT}}|${_sdr}|g" \
           -e "s|{{ORG_NAME}}|${_org}|g" \
           "$src" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"; return 2
  fi
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"; return 2
  fi
  # Substitutions are pure `s|...|g`, so a good render is line-for-line with its
  # source. Anything else is a short/failed render and must never be installed
  # over a working file -- a torn write wearing the costume of a successful
  # rename is the exact defect class XACA-1095 exists to close.
  local _a _b
  _a="$(wc -l < "$src" 2>/dev/null | tr -d '[:space:]')"
  _b="$(wc -l < "$tmp" 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$_b" ] || [ "$_a" != "$_b" ]; then
    rm -f "$tmp"; return 2
  fi

  printf '%s' "$tmp"
  return 0
}

# Install a validated render over its target by atomic rename.
#   $1 tmp   validated render (consumed on success)
#   $2 target
#   $3 mode  an octal mode, or "preserve" to keep the target's current mode.
#            REQUIRED and explicit by design: `mv` replaces the inode, so the
#            installed mode is whatever the temp carries, and mktemp creates at
#            0600 regardless of umask. There is no single correct default
#            across a heterogeneous target set.
# Read a file's permission bits as an octal string, portably. Echoes empty if
# it cannot be determined.
#
# DO NOT collapse this into `stat -f '%Lp' f || stat -c '%a' f`. That chain is
# wrong on GNU, and wrong in the silent direction: GNU coreutils `stat -f` is a
# VALID flag meaning "display filesystem status", so on Linux it EXITS 0 and
# prints a multi-line block about the filesystem (Namelen, Block size, Inodes).
# The `||` never fires, the caller's octal validation rejects the junk, and the
# mode silently falls back to a default -- i.e. the mode-preservation fix
# degrades into exactly the mode-clobbering bug it exists to prevent, on the one
# platform where nobody was looking. Caught by CI on ubuntu-latest, not locally.
#
# So: try each form and VALIDATE ITS OUTPUT is octal, rather than trusting an
# exit status to discriminate between the two implementations.
_aitf_file_mode() {
  local f="$1" m=""
  m="$(stat -c '%a' "$f" 2>/dev/null)"          # GNU coreutils
  case "$m" in ''|*[!0-7]*) m="" ;; esac
  if [ -z "$m" ]; then
    m="$(stat -f '%Lp' "$f" 2>/dev/null)"       # BSD / macOS
    case "$m" in ''|*[!0-7]*) m="" ;; esac
  fi
  printf '%s' "$m"
}

_aitf_install_rendered() {
  local tmp="$1" target="$2" mode="${3:-preserve}"
  if [ "$mode" = "preserve" ]; then
    mode="$(_aitf_file_mode "$target")"
    if [ -z "$mode" ]; then
      # Fail CLOSED (PR #836 review, BLOCKING). A "preserve" request that
      # cannot read the target's current mode must not guess -- falling back
      # to 644 answers an explicit keep-what's-there request with a widening
      # default, on a target set that includes a 600 credentials file. Refuse
      # the install; the caller (return 2, distinct from the generic mv
      # failure below) reports why and leaves the existing file untouched.
      return 2
    fi
  fi
  case "$mode" in
    ''|*[!0-7]*) mode=644 ;;
  esac
  chmod "$mode" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$target" 2>/dev/null
}

# NEVER-OVERWRITE basename list (PR #836 review, BLOCKING).
#
# The staleness gate below moved from `-nt` (XACA-1095: effectively never true
# against a git-sourced Cellar, so it fired only under --force) to `cmp -s` on
# rendered content. That is correct for ordinary templates, but it also means a
# LIVE, user-populated credentials file -- which by definition differs from the
# shipped template the moment a real key is pasted in -- now compares as
# "differs" on every single upgrade run, INCLUDING the unattended nightly
# auto-upgrade. Trying to make the content comparison smart enough to
# recognize "still a placeholder" vs. "populated with a real secret" is not a
# comparison this script should be trusted to get right in both directions.
# An explicit basename allowlist is the honest fix: these targets are never
# auto-overwritten by upgrade, full stop, regardless of --force.
#
# Reviewed all 17 shipped *.template basenames (find share/templates -name
# '*.template'): only secrets.env carries live secrets in the rendered output
# (ANTHROPIC_API_KEY, GITHUB_TOKEN). Add future basenames here as they ship --
# do not try to infer this by content instead.
_AITF_NEVER_OVERWRITE_BASENAMES="secrets.env"

_aitf_is_never_overwrite_basename() {
  local name="$1" entry
  for entry in $_AITF_NEVER_OVERWRITE_BASENAMES; do
    [ "$name" = "$entry" ] && return 0
  done
  return 1
}

update_templates() {
  print_section "Updating Templates"

  # SCOPE (XACA-1120): this phase covers ONLY files literally named `*.template`
  # under share/templates/, rendered into ${WORKING_DIR}/config/. It does NOT
  # cover kanban-helpers.sh, which is rendered from kanban-helpers.template.sh
  # by update_shell_helpers() -- a name that does not match the `*.template`
  # glob below, and a target that is not under config/. That distinction is not
  # cosmetic: XACA-1120 was filed as a CRITICAL ticket whose stated root cause
  # was "the Updating Templates phase short-circuits before re-rendering
  # kanban-helpers.sh". This phase cannot re-render kanban-helpers.sh, has
  # never rendered it, and its success line was being read as though it had.
  # Keep the scope note in the operator-visible output below, not just here.
  local templates_updated=0
  local templates_current=0
  local templates_absent=0
  local templates_failed=0
  local templates_protected=0

  if [ ! -d "${FRAMEWORK_DIR}/share/templates" ]; then
    print_warning "Templates directory not found in framework"
    return
  fi

  local templates
  templates=$(find "${FRAMEWORK_DIR}/share/templates" -name "*.template" 2>/dev/null)

  if [ -z "$templates" ]; then
    print_info "No config templates shipped in this release"
    return
  fi

  while IFS= read -r template; do
    [ -n "$template" ] || continue
    local template_name
    template_name=$(basename "$template" .template)
    local target_file="${WORKING_DIR}/config/${template_name}"

    # Target not installed -> nothing to refresh. COUNT IT. Previously this
    # `continue` was silent, so every template skipped here left
    # templates_updated at 0 and fell through to an unconditional
    # "All templates up to date" -- a success line that could not fail.
    #
    # PRECISION MATTERS HERE (PR #836 review). The directory itself is NOT
    # absent: install-fleet-monitor.sh does `mkdir -p "$AITEAMFORGE_DIR/config"`
    # (:880) and writes fleet-config.json (:109) and machine-identity.json
    # (:189) into it, and get_working_dir() resolves to that same
    # ${AITEAMFORGE_DIR:-$HOME/aiteamforge}. So ${WORKING_DIR}/config/ exists
    # fleet-wide. What is true, and what actually made the old success line
    # unfalsifiable, is narrower: NO shipped *.template basename has ever had
    # an installed counterpart in that directory. Verified by comparing all 17
    # shipped basenames against the directory's two occupants -- zero overlap.
    # The distinction is load-bearing: this render path is one added template
    # basename away from going live, not one created directory away, which is
    # exactly why the mode handling below is not a theoretical concern.
    if [ ! -f "$target_file" ]; then
      templates_absent=$((templates_absent + 1))
      continue
    fi

    # NEVER-OVERWRITE (PR #836 review, BLOCKING). Checked BEFORE any render or
    # backup work -- this basename is never touched by upgrade at all, not even
    # to the extent of writing a stray backup file beside it. REPORTED, not
    # silently skipped: the whole point of this ticket is that a phase must
    # not claim success (or quietly do nothing) about a file it did not
    # actually handle. See _aitf_is_never_overwrite_basename() above for why
    # this is a basename allowlist rather than a content heuristic.
    if _aitf_is_never_overwrite_basename "$template_name"; then
      print_warning "Skipping ${template_name}: contains live credentials and is never auto-overwritten by upgrade (not even under --force) - to pick up template changes, diff ${target_file} against the shipped template by hand"
      templates_protected=$((templates_protected + 1))
      continue
    fi

    # RENDER, don't `cp`. The prior implementation copied the raw template over
    # the target under a "this would call template processor / for now, just
    # copy" comment, which would install literal {{AITEAMFORGE_DIR}} /
    # {{ORG_NAME}} / {{SHARED_DEV_ROOT}} placeholders into a live config file.
    # Dead today only because no target exists; wrong the instant one does.
    #
    # DRY_RUN renders into $TMPDIR rather than beside the target, so a dry run
    # never writes into a live config directory. The sibling placement exists
    # only to make the install an atomic same-filesystem rename, and a dry run
    # does not install.
    local _placement="sibling"
    [ "$DRY_RUN" = true ] && _placement="tmpdir"

    local rendered="" _rc=0
    rendered="$(_aitf_render_template "$template" "$target_file" "$_placement")" || _rc=$?

    if [ "$_rc" -eq 1 ]; then
      print_warning "Could not create a temp file to render ${template_name} - skipping this template"
      templates_failed=$((templates_failed + 1))
      continue
    elif [ "$_rc" -eq 3 ]; then
      print_warning "Refusing to render ${template_name}: a substituted value contains a newline, which cannot be expressed safely in the substitution - leaving the existing copy untouched."
      templates_failed=$((templates_failed + 1))
      continue
    elif [ "$_rc" -ne 0 ]; then
      print_warning "Refusing to install ${template_name}: rendering produced an incomplete file - leaving the existing copy untouched."
      templates_failed=$((templates_failed + 1))
      continue
    fi

    # Staleness by RENDERED CONTENT, never mtime (XACA-1095): a git-sourced
    # Cellar keeps the original checkout mtime for files unchanged across
    # release tags, so `-nt` can be false forever against a newer target.
    if [ "$FORCE" != true ] && cmp -s "$rendered" "$target_file"; then
      templates_current=$((templates_current + 1))
      rm -f "$rendered"
      continue
    fi

    if [ "$DRY_RUN" = true ]; then
      # Report the ACTUAL reason. Under FORCE the file may be byte-identical,
      # and claiming it "differs" would be a small lie of exactly the kind this
      # ticket exists to remove.
      if cmp -s "$rendered" "$target_file"; then
        echo "Would update: ${template_name} (unchanged; --force re-installs regardless)"
      else
        echo "Would update: ${template_name} (installed copy differs from the shipped template)"
      fi
      templates_updated=$((templates_updated + 1))
      rm -f "$rendered"
      continue
    fi

    print_info "Updating ${template_name}..."
    # `cp -p`, not a bare `cp` (PR #836 review, BLOCKING). A bare cp creates the
    # backup at the DEFAULT mode under umask (typically 644), which for a
    # target that carries restricted-mode data leaves a permanent world- or
    # group-readable copy sitting beside the 600 original -- the exact
    # mode-widening class the preserve fix below exists to prevent, three
    # lines away from where it is enforced on the primary file. `-p` copies
    # the source's mode (and mtime) onto the backup instead of defaulting one.
    #
    # Captured in a variable, not re-globbed after the fact (subitem
    # XACA-1120-028, PR #836 review): the backup used to be written
    # unconditionally and left in place even when the install below never
    # happened, littering config/ with a stray copy of an unchanged file. On
    # any failure path here the backup is now removed -- there is nothing to
    # roll back to, because nothing was installed.
    local _template_backup="${target_file}.backup-$(date +%Y%m%d-%H%M%S)"
    # subitem XACA-1120-039 (PR #836 review round 4, BLOCKING): a failed --
    # or partially-written -- backup used to blank _template_backup here and
    # let the install proceed anyway, unprotected: if the subsequent atomic
    # rename went wrong there was nothing left to roll back to, which defeats
    # the entire point of taking a backup first. Verify the backup by
    # CONTENT, not just cp's exit status -- a `cp -p` interrupted mid-write
    # (disk full, killed process) can exit 0 with a short file on disk, which
    # a bare `|| _template_backup=""` would never catch. On either failure,
    # abort THIS file's install rather than installing over an unprotected
    # target, and clean up any partial artifact so it doesn't linger in
    # config/.
    if ! cp -p "$target_file" "$_template_backup" 2>/dev/null || ! cmp -s "$target_file" "$_template_backup"; then
      rm -f "$_template_backup"
      print_warning "Refusing to install ${template_name}: could not create a verified backup of the existing file - existing copy left in place"
      templates_failed=$((templates_failed + 1))
      rm -f "$rendered"
      continue
    fi

    # PRESERVE the target's mode -- never assert one (PR #836 review). These 17
    # targets have no single correct mode -- COUNTED, not asserted (PR #836
    # review round 4, subitem XACA-1120-035: an earlier pass here claimed "13
    # are *.sh" without running `find share/templates -name '*.template'`; the
    # real count is 8): 8 are *.sh (a flat 644 strips the exec bit), 4 are
    # launchd plists, 2 render CLAUDE.md, 2 are JSON, and 1 is the
    # secrets.env credentials file. secrets.env is excluded from this loop
    # entirely by the never-overwrite check above, so it never reaches this
    # install call -- but the preserve behavior stays fail-closed (see
    # _aitf_install_rendered) for every other target that carries a
    # non-default mode.
    local _install_rc=0
    _aitf_install_rendered "$rendered" "$target_file" preserve || _install_rc=$?
    if [ "$_install_rc" -eq 0 ]; then
      print_success "Updated ${template_name}"
      templates_updated=$((templates_updated + 1))
    elif [ "$_install_rc" -eq 2 ]; then
      print_warning "Refusing to install ${template_name}: could not determine the existing file's permission mode to preserve it - existing copy left in place"
      templates_failed=$((templates_failed + 1))
      rm -f "$rendered"
      [ -n "$_template_backup" ] && rm -f "$_template_backup"
    else
      print_warning "Could not install rendered ${template_name} - existing copy left in place"
      templates_failed=$((templates_failed + 1))
      rm -f "$rendered"
      [ -n "$_template_backup" ] && rm -f "$_template_backup"
    fi
  done <<< "$templates"

  # HONEST REPORT (XACA-1120 subitem -003): a line that prints on every run
  # regardless of what happened is not a check. Report each outcome separately,
  # and never claim "up to date" about files that are not installed.
  if [ "$templates_updated" -gt 0 ]; then
    # DRY_RUN never installs anything -- templates_updated only counts what a
    # real run WOULD update (subitem XACA-1120-027, PR #836 review). "Updated"
    # is past tense for work that did not happen; say "Would update" instead.
    if [ "$DRY_RUN" = true ]; then
      print_success "Would update ${templates_updated} config template(s)"
    else
      print_success "Updated ${templates_updated} config template(s)"
    fi
  fi
  if [ "$templates_current" -gt 0 ]; then
    print_success "${templates_current} config template(s) already current"
  fi
  if [ "$templates_protected" -gt 0 ]; then
    print_warning "${templates_protected} config template(s) skipped - contain live credentials and are never auto-overwritten by upgrade"
  fi
  if [ "$templates_failed" -gt 0 ]; then
    print_warning "${templates_failed} config template(s) could not be rendered or installed"
  fi
  # Only claim "nothing to do" when nothing actually happened -- including no
  # failures and no protected skips. A run dominated by render failures
  # previously reported "${templates_absent} template(s) have no installed
  # counterpart" with templates_absent at 0, which is both wrong and
  # reassuring.
  if [ "$templates_updated" -eq 0 ] && [ "$templates_current" -eq 0 ] && [ "$templates_failed" -eq 0 ] && [ "$templates_protected" -eq 0 ]; then
    print_info "No config templates to update: ${templates_absent} shipped template(s) have no installed counterpart under ${WORKING_DIR}/config/"
  fi
  print_info "Note: this phase does not cover kanban-helpers.sh - see the \"Updating Shell Helpers\" section below."
}

# Update LCARS UI
update_lcars() {
  print_section "Updating LCARS UI"

  local lcars_source="${FRAMEWORK_DIR}/share/lcars-ui"
  local lcars_target="${WORKING_DIR}/lcars-ui"

  if [ ! -d "$lcars_source" ]; then
    print_warning "LCARS UI not found in framework"
    return
  fi

  if [ ! -d "$lcars_target" ]; then
    print_warning "LCARS UI not installed in working directory"
    return
  fi

  print_info "Syncing LCARS UI files..."

  if [ "$DRY_RUN" = false ]; then
    # Sync files. Preserve the user-customized TOP-LEVEL runtime dir lcars-ui/config/
    # (per-team customizations) — but NOTHING else. XACA-0600: the exclude MUST be
    # anchored with a leading slash so it matches ONLY lcars-ui/config/ at the transfer
    # root. An unanchored 'config/' matches config/ at ANY depth and silently strips the
    # SHIPPED data dir lcars-ui/team_transfer/config/ (the per-team .yaml definitions),
    # which left upgraded tap machines unable to import/export ("No team_transfer config
    # for team X"). Fresh installs (cp -r) were unaffected; only upgrades dropped it.
    rsync -av --exclude '/config/' \
      "${lcars_source}/" "${lcars_target}/"

    print_success "LCARS UI updated"

    # XACA-0600 regression guard: team_transfer/config/ is shipped data that MUST track
    # the framework. If the installed yaml count diverges from the share (e.g. a future
    # exclude-pattern regression or a partial copy), warn loudly but do not fail the
    # upgrade — a stale config is recoverable, a half-applied upgrade is worse.
    local tt_src="${lcars_source}/team_transfer/config"
    local tt_dst="${lcars_target}/team_transfer/config"
    if [ -d "$tt_src" ]; then
      # Include regular files AND symlinks: 3 of the per-team configs are intra-dir
      # symlink aliases (e.g. medical.yaml -> medical-general.yaml). rsync -a ships
      # them as symlinks, so a -type f count would under-report and let a dropped
      # alias slip past the guard.
      #
      # XACA-1337-016: compare by NAME, not count. rsync runs without --delete, so a
      # yaml the framework STOPPED shipping (the client-specific freelance-<client>-*
      # configs moved to the per-machine overlay ~/.aiteamforge/team_transfer/config/)
      # lingers in the installed copy. A count comparison then warned on every upgrade
      # forever. What matters is that every framework yaml reached the install.
      local missing_tt="" f base
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        base="${f##*/}"
        if [ ! -e "$tt_dst/$base" ] && [ ! -L "$tt_dst/$base" ]; then
          missing_tt="${missing_tt} ${base}"
        fi
      done <<EOF_TT
$(find "$tt_src" -maxdepth 1 -name '*.yaml' \( -type f -o -type l \) 2>/dev/null)
EOF_TT
      if [ -n "$missing_tt" ]; then
        print_warning "team_transfer/config yaml missing from install:${missing_tt} (import/export may be impaired — re-run upgrade or report XACA-0600)"
      fi
    fi
  else
    echo "Would sync: ${lcars_source}/ -> ${lcars_target}/"
  fi
}

# XACA-1429: kanban-hooks/integrations/ was renamed kanban-hooks/kanban_credentials/.
# LCARS puts kanban-hooks/ at sys.path[0], so a leftover integrations/ package
# shadows lcars-ui/integrations and disables every LCARS import/sync endpoint.
# The hooks copy is additive (never deletes), so retire the old dir explicitly.
# Moved aside, never deleted (credential data lives in ~/dev-team/config, not
# here), and only when it holds nothing but files we used to ship.
retire_legacy_kanban_integrations() {
  local hooks_dir="$1"
  local legacy="${hooks_dir}/integrations"
  [ -d "$legacy" ] || return 0

  local entry name
  for entry in "$legacy"/* "$legacy"/.[!.]*; do
    [ -e "$entry" ] || continue
    name=$(basename "$entry")
    case "$name" in
      __init__.py|credential_cli.py|credential_store.py|jira_provider.py|keychain.py|__pycache__|.DS_Store) ;;
      *)
        print_warning "Legacy ${legacy} contains unexpected '${name}'; left in place. Rename or remove it by hand: it shadows LCARS integrations (XACA-1429)"
        return 0
        ;;
    esac
  done

  local retired="${legacy}.xaca-1429-retired-$(date +%Y%m%d%H%M%S)"
  if mv "$legacy" "$retired"; then
    print_info "Retired legacy kanban-hooks/integrations -> $(basename "$retired") (XACA-1429)"
  else
    print_warning "Could not retire ${legacy}; LCARS issue import will stay disabled until it is moved (XACA-1429)"
  fi
  return 0
}

# Update kanban hooks (Python lifecycle hooks consumed by LCARS + kanban-helpers).
# BUGFIX XACA-0558: in-place upgrades previously never synced kanban-hooks, so a
# `brew upgrade` that shipped a new aiteamforge_paths.py to the Cellar left the
# runtime copy stale (e.g. missing build_team_code_map -> LCARS import warning,
# fallback to hardcoded dirs). Fresh installs were unaffected because
# install-kanban.sh recopies the directory. Mirrors install_kanban_hooks.
update_kanban_hooks() {
  print_section "Updating Kanban Hooks"

  local hooks_source="${FRAMEWORK_DIR}/share/kanban-hooks"
  local hooks_target="${WORKING_DIR}/kanban-hooks"

  if [ ! -d "$hooks_source" ]; then
    print_warning "Kanban hooks not found in framework"
    return
  fi

  if [ ! -d "$hooks_target" ]; then
    print_warning "Kanban hooks not installed in working directory"
    return
  fi

  print_info "Syncing kanban hooks..."

  if [ "$DRY_RUN" = false ]; then
    # Additive sync (no --delete) mirrors install_kanban_hooks: refresh
    # framework-shipped hooks while preserving any operator-added files.
    rsync -av "${hooks_source}/" "${hooks_target}/"
    chmod +x "${hooks_target}"/*.py 2>/dev/null || true
    retire_legacy_kanban_integrations "${hooks_target}"
    print_success "Kanban hooks updated"
  else
    echo "Would sync: ${hooks_source}/ -> ${hooks_target}/"
    if [ -d "${hooks_target}/integrations" ]; then
      echo "Would retire legacy: ${hooks_target}/integrations (XACA-1429)"
    fi
  fi
}

# XACA-0751: Knowledge-repo provisioning on the UPGRADE path.
#
# install_knowledge_repo() (XACA-0747) makes ~/knowledge a real git clone of the
# canonical knowledge repo. Its ONLY call site was install_kanban_system(), which
# runs on a fresh `aiteamforge setup` — NOT on `aiteamforge upgrade`. So every
# already-installed box (the whole fleet) upgraded to a kb-knowledge-carrying
# release yet never received the ~/knowledge directory those 15 helpers operate
# on (confirmed empirically: M4Mini on 0.17.0 with no ~/knowledge). Same bug
# class as XACA-0558 / XACA-0608 (update_kanban_hooks / update_runtime_helpers):
# install-time provisioning the upgrade path never learned about.
#
# We REUSE install_knowledge_repo verbatim — it already handles all four states
# (existing clone -> fetch + ff-only; auth-gate soft-skip; M1Pro husk -> move
# aside, never delete; fresh machine -> clone), is DRY_RUN-aware, honors
# HOME / KB_KNOWLEDGE_GLOBAL_ROOT / KB_KNOWLEDGE_REPO_URL / KB_KNOWLEDGE_SKIP_
# HOOK_SETUP, and is fail-soft by design (always returns 0). We do NOT reimplement
# it (contrast update_kanban_hooks, which re-derives a plain rsync).
#
# Everything runs in a SUBSHELL, for two hard reasons:
#   1. install-kanban.sh opens with `set -euo pipefail`; sourcing it in-process
#      would leak `set -u` into the remainder of the upgrade (which runs `set -eo`
#      WITHOUT -u by design) and abort on the first unset variable. The subshell
#      contains the option change.
#   2. Fail-soft: the nightly auto-upgrade LaunchAgent runs unattended. A knowledge
#      remote that is unreachable / unauthorized (M1Pro's current state — its
#      deploy key is not yet authorized) must NOT fail the upgrade. install_
#      knowledge_repo already soft-skips, but the trailing `|| ...` on the subshell
#      guarantees that even a sourcing error or an unforeseen non-zero exit cannot
#      abort the parent under `set -e`.
# DRY_RUN and all KB_KNOWLEDGE_* overrides are inherited by the subshell (child
# shells inherit non-exported vars too), so `--dry-run` and every override hold.
update_knowledge_repo() {
  print_section "Updating Knowledge Repository"

  local installer="${LIBEXEC_DIR}/installers/install-kanban.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-kanban.sh not found ($installer) — skipping knowledge-repo provisioning"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    print_info "Would ensure ~/knowledge is provisioned (clone / fast-forward; auth-gated soft-skip; dirty clone left for the sync daemon)"
  else
    print_info "Ensuring ~/knowledge is provisioned (idempotent; fail-soft)..."
  fi

  # Subshell isolates install-kanban.sh's `set -u`; the `||` branch keeps the
  # upgrade fail-soft even if sourcing or provisioning errors. Redirect applies
  # ONLY to the `source` line — install_knowledge_repo's own info/warn/success
  # output still flows to the console.
  if (
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      install_knowledge_repo
    ); then
    print_success "Knowledge repository check complete"
  else
    print_warning "Knowledge-repo provisioning skipped (non-fatal; upgrade continues)"
  fi
  return 0
}

# Materialize the knowledge-sync LaunchAgent onto EXISTING fleet machines
# (XACA-0761). install_knowledge_sync_launchagent's ONLY call site was
# install_kanban_system() (fresh `aiteamforge setup` only) — same defect
# class as update_knowledge_repo's own header comment describes for
# XACA-0747/0751: install-time-only provisioning never reaches boxes that
# were already installed before this feature shipped. This function is the
# fix — it runs install_knowledge_sync_launchagent from the nightly
# auto-upgrade LaunchAgent so every fleet machine eventually gets the daemon,
# not just fresh installs.
#
# We REUSE install_knowledge_sync_launchagent verbatim (same idiom as
# update_knowledge_repo reusing install_knowledge_repo above) rather than
# re-implementing the render+load logic here — it already handles the
# fail-soft ~/knowledge-is-a-real-clone gate, missing-script/template
# soft-skips, and the XACA-0651-009 launchctl-list load-verify pattern.
# install_knowledge_sync_launchagent is CONTENT-GATED (XACA-1933): it renders
# the plist to a pipe and compares it, the script and the loaded label with
# what is on disk / in launchd. It writes and reloads only what differs, so a
# machine that never received the plist is caught up, and one that is current
# is left alone: no rewrite, and no reload (a reload of this RunAtLoad job
# would run a sync). It is also DRY-RUN-AWARE: it reads DRY_RUN through
# _knowledge_dry_run, which the subshell below inherits even though DRY_RUN
# is not exported. With DRY_RUN=true it only previews: no file writes and no
# launchctl load/unload. Before XACA-1933 it re-rendered and reloaded on every
# call, and `upgrade --dry-run` really reinstalled the agent.
# tests/test-xaca-1933-knowledge-sync-dry-run.sh guards both contracts.
#
# Unlike update_knowledge_repo, install_knowledge_sync_launchagent DOES read
# $AITEAMFORGE_DIR and $INSTALL_ROOT (to resolve the plist template, the
# script source, and both install destinations) — but neither is guaranteed
# to be exported into this process the way aiteamforge-setup.sh explicitly
# `export`s them before invoking installers. So, unlike update_knowledge_repo,
# we explicitly set both inside the subshell from this script's own
# WORKING_DIR / FRAMEWORK_DIR (the upgrade path's equivalents, see
# get_working_dir / get_framework_dir in libexec/lib/config.sh) before
# sourcing — install-kanban.sh itself never defines either var, it only
# consumes them.
#
# Same subshell rationale as update_knowledge_repo: (1) install-kanban.sh's
# `set -euo pipefail` must not leak into the rest of this `set -eo` (no -u)
# upgrade script, and (2) the nightly auto-upgrade LaunchAgent runs
# unattended, so a sourcing error or unexpected non-zero exit must never
# abort the parent upgrade — the trailing `|| ...` branch guarantees that.
update_knowledge_sync() {
  print_section "Updating knowledge-sync LaunchAgent"

  local installer="${LIBEXEC_DIR}/installers/install-kanban.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-kanban.sh not found ($installer) — skipping knowledge-sync LaunchAgent"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    print_info "Would materialize the knowledge-sync LaunchAgent if ~/knowledge is a real git clone (fail-soft skip otherwise)"
  else
    print_info "Ensuring knowledge-sync LaunchAgent is installed (idempotent; fail-soft)..."
  fi

  # Subshell isolates install-kanban.sh's `set -u` (see rationale above);
  # AITEAMFORGE_DIR / INSTALL_ROOT are set here — not exported — so they
  # apply only inside this subshell and never leak into the rest of the
  # upgrade run.
  if (
      AITEAMFORGE_DIR="${WORKING_DIR}"
      INSTALL_ROOT="${FRAMEWORK_DIR}"
      export AITEAMFORGE_DIR INSTALL_ROOT
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      install_knowledge_sync_launchagent
    ); then
    print_success "Knowledge-sync LaunchAgent check complete"
  else
    print_warning "Knowledge-sync LaunchAgent provisioning skipped (non-fatal; upgrade continues)"
  fi
  return 0
}

# Canonical aux-script map (XACA-0558, extended XACA-0608). SINGLE source of
# truth: update_aux_scripts consumes it to know what to refresh, and
# update_runtime_helpers reads the scripts/-destined basenames out of it to
# EXCLUDE them from its self-maintaining sweep — so no file is refreshed twice
# (one owner per file). Emit one "source_filename|destination_path" per line.
_xaca0608_aux_script_map() {
  cat <<EOF
kanban-board-check.sh|${WORKING_DIR}/kanban-board-check.sh
kanban-restore-helper.sh|${WORKING_DIR}/kanban-restore-helper.sh
kanban-backup.py|${WORKING_DIR}/kanban-backup.py
lcars-health-check.sh|${WORKING_DIR}/lcars-health-check.sh
kb-cr.sh|${WORKING_DIR}/scripts/kb-cr.sh
auto-upgrade.sh|${WORKING_DIR}/scripts/auto-upgrade.sh
cellar-watch-trigger.sh|${WORKING_DIR}/scripts/cellar-watch-trigger.sh
deploy-worktree-personas.sh|${WORKING_DIR}/scripts/deploy-worktree-personas.sh
kb-port-reconcile|${WORKING_DIR}/scripts/kb-port-reconcile
kb-sync-personas|${WORKING_DIR}/scripts/kb-sync-personas
kb-sync-plugins|${WORKING_DIR}/scripts/kb-sync-plugins
worktree-helpers.sh|${WORKING_DIR}/worktree-helpers.sh
iterm2_badge_helper.sh|${WORKING_DIR}/iterm2_badge_helper.sh
EOF
}

# Emit the basenames from the aux map whose destination is WORKING_DIR/scripts/*
# — update_runtime_helpers uses this to avoid double-refreshing them. Derived
# from _xaca0608_aux_script_map so the two stay in lockstep automatically.
_xaca0608_aux_scriptdir_basenames() {
  local name dst
  while IFS='|' read -r name dst; do
    [ -n "$name" ] || continue
    case "$dst" in
      "${WORKING_DIR}/scripts/"*) echo "$name" ;;
    esac
  done < <(_xaca0608_aux_script_map)
}

# XACA-1143 (Architecture A, ratified 2026-09-09): mandatory-materialize set
# for update_aux_scripts(), mirroring the _xaca0673_mandatory_materialize_basenames
# pattern used by update_runtime_helpers() below — but that IS a different list
# reached from a different loop. _xaca0673's set is consumed only inside
# update_runtime_helpers(), whose destination is WORKING_DIR/scripts/*; it is
# never read by update_aux_scripts(), whose entries (this map) can be
# root-destined. Adding a basename to the wrong list refreshes a copy that
# was never the problem and leaves the real gap untouched — that was the
# ticket's original (corrected) prescription.
#
# Originating incident: share/templates/aiteamforge-env.sh sources
# "$AITEAMFORGE_DIR/worktree-helpers.sh" behind an `[ -f ]` guard, and
# worktree-aliases.sh prints "✓ Worktree helpers loaded" immediately before
# that guarded source line — so a shell announces a load that silently never
# happened. worktree-helpers.sh IS already in _xaca0608_aux_script_map
# (root-destined), but update_aux_scripts()'s per-entry
# "[ ! -f $target ] && continue" guard skips every entry that is not already
# installed — so a machine that never had this file at the root (never
# installed, or installed before XACA-0594 added the map entry) could never
# get it from `aiteamforge upgrade`, no matter how many upgrades ran.
#
# Keep this set MINIMAL, same discipline as _xaca0673's: only add a basename
# here when it is a genuinely always-required file whose absence has been
# independently measured, not by inference from this file being broken. Only
# worktree-helpers.sh has been measured (M4Mini) — the aux map's OTHER
# root-destined entries (kanban-board-check.sh, kanban-restore-helper.sh,
# kanban-backup.py, lcars-health-check.sh) are deliberately left on the
# existing refresh-only-if-present path; sweeping them in here without
# evidence would be scope creep beyond what this ticket verified.
# Newline-delimited basenames; exact-line membership test (same idiom as
# _xaca0673_mandatory_materialize_basenames).
#
# XACA-1144-003: iterm2_badge_helper.sh — added under the same "genuinely
# always-required, independently measured" discipline as worktree-helpers.sh
# above, not by inference. Newly tap-shipped as of XACA-1144-002: `find
# homebrew-tap -name iterm2_badge_helper.sh` returned ZERO matches before that
# change, meaning it is a HARD ZERO on every existing consumer box, not merely
# a sometimes-missing file behind a broken guard. It is root-destined
# ($AITEAMFORGE_DIR/iterm2_badge_helper.sh — all four canonical call sites
# probe exactly that path) and is now in _xaca0608_aux_script_map() above, so
# without this entry update_aux_scripts()'s "[ ! -f $target ] && continue"
# guard would skip every already-installed box forever, identical to the
# worktree-helpers.sh gap this list exists to close. Deliberately NOT added to
# _xaca0673_mandatory_materialize_basenames() — that list is consumed only by
# update_runtime_helpers(), whose destination is WORKING_DIR/scripts/*; this
# file lands at WORKING_DIR root, so that would be the wrong list (see the
# XACA-1143 comment above this function for the failure mode of getting that
# swap backwards).
#
# XACA-1261: kb-sync-personas — same reasoning as worktree-helpers.sh/
# iterm2_badge_helper.sh above, not by inference: this file has ZERO
# sync_file/aux-map entries before this ticket (root cause of XACA-1261 —
# "no supported way to deploy or drift-check personas on any machine that
# actually hosts teams"), so EVERY existing consumer box is missing it, not
# merely some. It is scripts/-destined ($AITEAMFORGE_DIR/scripts/
# kb-sync-personas — now in _xaca0608_aux_script_map() above), so without this
# entry update_aux_scripts()'s "[ ! -f $target ] && continue" guard would skip
# every already-installed box forever. Deliberately NOT added to
# _xaca0673_mandatory_materialize_basenames() — that list feeds
# update_runtime_helpers()'s *.sh/*.py (+ 4 named extensionless exceptions)
# glob sweep, and kb-sync-personas is extensionless and not one of those 4
# exceptions; it is fully owned by the aux-script-map path above, so THIS is
# the list it belongs in, not that one (same swap-it-backwards failure mode
# the XACA-1143 comment above warns about). personas-manifest.json (its
# config) is NOT listed here — it must ship unmodified with no rendering
# step, so it does not go through this scripts/-destined, render+chmod+x aux
# map/mandatory-list pair at all; see update_personas_manifest() instead.
#
# XACA-1599-006: kb-sync-plugins -- same reasoning as kb-sync-personas above, measured rather than
# inferred: no install or upgrade step referenced it before this ticket (sync-tap.sh mirrored it
# into share/scripts/ only), so EVERY existing consumer is missing it and the update_aux_scripts()
# "[ ! -f $target ] && continue" guard would skip every already-installed box forever. Extensionless
# and scripts/-destined, so this is the list it belongs in. plugins-manifest.json is data and goes
# through update_plugins_manifest(), not this pair.
#
# XACA-1625: kb-port-reconcile -- measured, not inferred. The tap first shipped
# share/scripts/kb-port-reconcile on 2026-06-09 (7a8294fd, XACA-0626); fresh installs
# get it (setup's bulk share/scripts copy + install-kanban.sh), but its only upgrade
# path is the aux-map line above, which update_aux_scripts() SKIPS when the target is
# absent. So every box installed before 2026-06-09 and only ever upgraded since has
# never received it. Extensionless and scripts/-destined, so this is its list. Found
# by tests/test-xaca-1625-extensionless-upgrade-coverage.sh.
_xaca1143_aux_mandatory_materialize_basenames() {
  cat <<'EOF'
worktree-helpers.sh
iterm2_badge_helper.sh
kb-sync-personas
kb-sync-plugins
kb-port-reconcile
EOF
}

# Update standalone helper scripts that install-kanban.sh copies individually but
# the upgrade path previously skipped (same bug class as kanban-hooks, XACA-0558).
# Each entry is "source_filename|destination_path"; sources live under
# share/scripts. Only refreshes scripts that are already installed (matches the
# update_shell_helpers convention — upgrade does not create newly-shipped files).
#
# XACA-0608 (extended): these are now laid down through the SAME rewrite-aware
# render the install path uses (_xaca0608_render_team_script), not a plain cp.
# Several of these files carry the literal ~/dev-team / $HOME/dev-team path
# pattern (kb-cr.sh, deploy-worktree-personas.sh, lcars-health-check.sh,
# worktree-helpers.sh) and were previously shipping UN-rewritten on upgrade —
# the working-dir copy ended up pointing at ~/dev-team on tap machines. The sed
# rewrite is a safe no-op for the members that don't carry the pattern, so
# routing the whole map through the render unifies the laydown and closes the
# latent gap without a separate code path. The render-helper's source-of-truth
# is install's _xaca0483_install_script (kept in lockstep — k501 sibling pair).
#
# AGGREGATE_SCRIPT_DIR_FILES (below) lists the basenames this function owns that
# land under WORKING_DIR/scripts/; update_runtime_helpers reads it to EXCLUDE
# them from its self-maintaining sweep so no file is refreshed twice (XACA-0608).
update_aux_scripts() {
  print_section "Updating Helper Scripts"

  local scripts_source="${FRAMEWORK_DIR}/share/scripts"
  local updated=0

  local script_map=()
  local _aux_line
  while IFS= read -r _aux_line; do
    [ -n "$_aux_line" ] && script_map+=("$_aux_line")
  done < <(_xaca0608_aux_script_map)

  local entry name target source
  for entry in "${script_map[@]}"; do
    name="${entry%%|*}"
    target="${entry#*|}"
    source="${scripts_source}/${name}"

    if [ ! -f "$source" ]; then
      continue
    fi

    # Refresh only what this machine already installed — EXCEPT mandatory
    # entries, which must be materialised even when absent (XACA-1143; see
    # _xaca1143_aux_mandatory_materialize_basenames above). Same idiom as
    # update_runtime_helpers()'s absent-target check further down this file.
    if [ ! -f "$target" ]; then
      case $'\n'"$(_xaca1143_aux_mandatory_materialize_basenames)"$'\n' in
        *$'\n'"${name}"$'\n'*) : ;;   # mandatory — materialise it
        *) continue ;;                 # optional — skip if absent (unchanged)
      esac
    fi

    # [ "$source" -nt "$target" ] is true when $target does not exist (POSIX
    # test semantics: file1 -nt file2 is true if file1 exists and file2 does
    # not), so a mandatory entry that just cleared the absent-target check
    # above falls straight through to the render below with no further change.
    if [ "$source" -nt "$target" ] || [ "$FORCE" = true ]; then
      print_info "Updating ${name}..."
      if [ "$DRY_RUN" = false ]; then
        mkdir -p "$(dirname "$target")"
        # XACA-0608: rewrite-aware render (sets exec bit). The ~/dev-team ->
        # WORKING_DIR sed is a no-op for files without the pattern, so this is a
        # safe drop-in for the prior `cp` + `chmod +x`.
        _xaca0608_render_team_script "$source" "$target"
        print_success "Updated ${name}"
        updated=$((updated + 1))
      else
        echo "Would update: ${name}"
        updated=$((updated + 1))
      fi
    fi
  done

  if [ $updated -eq 0 ]; then
    print_success "All helper scripts up to date"
  else
    print_success "Updated ${updated} helper script(s)"
  fi
}

# XACA-1261: Refresh personas-manifest.json — kb-sync-personas' own config
# (dev-team-authored per-team deployment roster), colocated with the script
# in share/scripts/ (see sync-tap.sh's XACA-1261 comment) but delivered to
# $AITEAMFORGE_DIR/.claude/personas-manifest.json, NOT $AITEAMFORGE_DIR/
# scripts/ — the same path kb-sync-personas' own
# $DEV_TEAM/.claude/personas-manifest.json resolution expects in consumer
# mode ($DEV_TEAM == $AITEAMFORGE_DIR there).
#
# Deliberately NOT folded into _xaca0608_aux_script_map()/update_aux_scripts():
# every entry in that map is laid down via _xaca0608_render_team_script,
# which both sed-rewrites ~/dev-team-shaped literals AND unconditionally
# chmod +x's the target. XACA-1261-002's design requires the manifest ship
# UNMODIFIED (no per-machine rendering step) — the sed rewrite is a
# behavior-changing risk for a data file whose content is JSON path/team
# data, not a shell script, and chmod +x on a JSON config is simply wrong.
# So this gets its own small function, doing a plain `cp` (no render, no exec
# bit), mirroring update_aux_scripts()'s conditional-refresh shape
# (mandatory-materialize since every existing consumer is missing this file —
# same reasoning as kb-sync-personas itself in
# _xaca1143_aux_mandatory_materialize_basenames — but there is exactly one
# file here, so a full map entry would be overhead, not clarity).
update_personas_manifest() {
  print_section "Updating Persona Deployment Manifest"

  local source="${FRAMEWORK_DIR}/share/scripts/personas-manifest.json"
  local target="${WORKING_DIR}/.claude/personas-manifest.json"

  if [ ! -f "$source" ]; then
    print_warning "personas-manifest.json not found at ${source} — skipping"
    return 0
  fi

  # Mandatory-materialize: refresh if newer, OR create if this consumer never
  # had it (every consumer predates XACA-1261, so this branch is what actually
  # gets the file onto an already-installed box).
  if [ ! -f "$target" ] || [ "$source" -nt "$target" ] || [ "$FORCE" = true ]; then
    print_info "Updating personas-manifest.json..."
    if [ "$DRY_RUN" = false ]; then
      mkdir -p "$(dirname "$target")"
      cp "$source" "$target"
      print_success "Updated personas-manifest.json"
    else
      echo "Would update: personas-manifest.json"
    fi
  else
    print_success "personas-manifest.json up to date"
  fi
}

# XACA-1599-006: Refresh plugins-manifest.json -- kb-sync-plugins' own config, colocated with the
# script in share/scripts/ (see sync-tap.sh) but delivered to
# $AITEAMFORGE_DIR/.claude/plugins-manifest.json, the path the tool resolves as
# $DEV_TEAM/.claude/plugins-manifest.json in consumer mode. A plain cp, no rendering and no exec
# bit, for the same reasons as update_personas_manifest() above (a data file, not a shell script).
# Mandatory-materialize: every existing consumer is missing it.
update_plugins_manifest() {
  print_section "Updating Claude Plugins Manifest"

  local source="${FRAMEWORK_DIR}/share/scripts/plugins-manifest.json"
  local target="${WORKING_DIR}/.claude/plugins-manifest.json"

  if [ ! -f "$source" ]; then
    print_warning "plugins-manifest.json not found at ${source} — skipping"
    return 0
  fi

  if [ ! -f "$target" ] || [ "$source" -nt "$target" ] || [ "$FORCE" = true ]; then
    print_info "Updating plugins-manifest.json..."
    if [ "$DRY_RUN" = false ]; then
      mkdir -p "$(dirname "$target")"
      cp "$source" "$target"
      print_success "Updated plugins-manifest.json"
    else
      echo "Would update: plugins-manifest.json"
    fi
  else
    print_success "plugins-manifest.json up to date"
  fi
}

# Update per-team startup/shutdown + station scripts (XACA-0608).
#
# BUGFIX XACA-0608: in-place upgrades never refreshed the per-team launch
# scripts that the install path lays into the working dir. install-team.sh
# (parametric branch, XACA-0483/0484) copies share/scripts/teams/<team>-startup.sh,
# <team>-shutdown.sh and the station scripts under <team>/scripts/*.sh into
# WORKING_DIR with a ~/dev-team -> $AITEAMFORGE_DIR path rewrite, but the upgrade
# command's update_* set omitted them entirely. Result: a machine's working-dir
# <team>-startup.sh stayed FROZEN at install-time even after `brew upgrade` shipped
# a newer one to the Cellar (e.g. M1Pro on 0.12.12 still ran the old cksum LCARS
# port logic, 0 occurrences of resolve_lcars_port, because the XACA-0590 resolver
# script was never laid down). Same refresh-gap class as XACA-0558 (kanban-hooks)
# / XACA-0585 (lcars-health) and a k501 sibling-drift datapoint (install grew the
# team-script laydown; upgrade's refresh map never followed).
#
# Design:
#   • LOOP over the shipped share/scripts/teams/*-startup.sh (self-maintaining —
#     a newly-added team is covered with no edit here; avoids re-introducing the
#     hardcoded-list drift this bug came from).
#   • Refresh ONLY scripts that are ALREADY installed in WORKING_DIR (matches the
#     update_aux_scripts / update_shell_helpers convention — upgrade must not
#     materialise files for teams the user never installed).
#   • Apply the SAME ~/dev-team -> $WORKING_DIR sed rewrite that install's
#     _xaca0483_install_script() performs. These scripts carry literal ~/dev-team
#     references (incl. the iterm2_window_manager.py top-level special case); a
#     plain cp would ship broken paths to tap machines. The on-disk copy diverges
#     from source by design (path rewrite), so an mtime/-nt guard would either
#     always trip or never trip depending on clock skew — instead we re-render
#     unconditionally (cheap) when the target exists, matching the install path's
#     "always re-install, substitution is cheap" stance for path-rewritten files.
#   • Preserve exec bits (chmod +x), mirroring the installer.
#   • These are STATELESS launch scripts: they carry no per-machine rendered values
#     other than the ~/dev-team -> $AITEAMFORGE_DIR path rewrite (verified: no
#     un-rendered {{VAR}} template SLOTS in share/scripts/teams/ — the path-only
#     rewrite leaves any literal {{VAR}} sed-logic/comments untouched). Re-rendering
#     with the same rewrite install uses is therefore a faithful refresh, not a clobber.
_xaca0608_render_team_script() {
  # Mirror of install-team.sh::_xaca0483_install_script — keep these two sed
  # chains in lockstep (k501 sibling pair). The iterm2_window_manager.py special
  # case must come BEFORE the general ~/dev-team mapping.
  #
  # XACA-1143-005: source scripts can also carry an ABSOLUTE literal, e.g.
  # /Users/darrenehlers/dev-team, baked in from whichever machine authored
  # them (measured: share/scripts/worktree-helpers.sh's WT_ACADEMY_BASE).
  # The ~/, $HOME/, ${HOME}/ forms above never match that literal string, so
  # it survived the rewrite unchanged and shipped a nonexistent path to every
  # other machine. Matched generically — no hardcoded username, and not
  # /Users-only (a /home/<user> author box must work too) — via
  # [^/]\{1,\} for the single path segment between the home root and
  # /dev-team. That single-segment constraint is load-bearing: it is what
  # keeps this from also matching WT_COMMAND_BASE's unrelated
  # "/Users/Shared/Development/Main Event/dev-team" (a different team's repo
  # that merely happens to end in the same basename) — [^/] cannot cross the
  # extra "/" components in that deeper path, so only a true
  # <home-root>/<user>/dev-team shape matches.
  local src="$1" dst="$2"
  # XACA-1240: atomic write -- $dst may be the script running this upgrade.
  _aitf_atomic_write_script "$dst" sed -e "s|\$HOME/dev-team/iterm2_window_manager.py|${WORKING_DIR}/scripts/iterm2_window_manager.py|g" \
      -e "s|\${HOME}/dev-team/iterm2_window_manager.py|${WORKING_DIR}/scripts/iterm2_window_manager.py|g" \
      -e "s|~/dev-team/iterm2_window_manager.py|${WORKING_DIR}/scripts/iterm2_window_manager.py|g" \
      -e "s|/Users/[^/]\{1,\}/dev-team/iterm2_window_manager.py|${WORKING_DIR}/scripts/iterm2_window_manager.py|g" \
      -e "s|/home/[^/]\{1,\}/dev-team/iterm2_window_manager.py|${WORKING_DIR}/scripts/iterm2_window_manager.py|g" \
      -e "s|\$HOME/dev-team|${WORKING_DIR}|g" \
      -e "s|\${HOME}/dev-team|${WORKING_DIR}|g" \
      -e "s|~/dev-team|${WORKING_DIR}|g" \
      -e "s|/Users/[^/]\{1,\}/dev-team\([^A-Za-z0-9_-]\)|${WORKING_DIR}\1|g" \
        -e "s|/Users/[^/]\{1,\}/dev-team$|${WORKING_DIR}|g" \
      -e "s|/home/[^/]\{1,\}/dev-team\([^A-Za-z0-9_-]\)|${WORKING_DIR}\1|g" \
        -e "s|/home/[^/]\{1,\}/dev-team$|${WORKING_DIR}|g" \
      "$src"
}

update_team_scripts() {
  print_section "Updating Team Launch Scripts"

  local teams_source="${FRAMEWORK_DIR}/share/scripts/teams"

  if [ ! -d "$teams_source" ]; then
    print_warning "Team scripts not found in framework"
    return
  fi

  local updated=0
  local startup_src team_id

  # Self-maintaining loop: derive team ids from the shipped *-startup.sh names.
  for startup_src in "$teams_source"/*-startup.sh; do
    [ -f "$startup_src" ] || continue
    team_id="$(basename "$startup_src" -startup.sh)"

    # Top-level startup/shutdown pair: source -> WORKING_DIR/<team>-{startup,shutdown}.sh
    local kind src target
    for kind in startup shutdown; do
      src="${teams_source}/${team_id}-${kind}.sh"
      target="${WORKING_DIR}/${team_id}-${kind}.sh"
      [ -f "$src" ] || continue
      # Refresh only if already installed (do not materialise opted-out teams).
      [ -f "$target" ] || continue
      print_info "Updating ${team_id}-${kind}.sh..."
      if [ "$DRY_RUN" = false ]; then
        _xaca0608_render_team_script "$src" "$target"
        print_success "Updated ${team_id}-${kind}.sh"
      else
        echo "Would update: ${team_id}-${kind}.sh"
      fi
      updated=$((updated + 1))
    done

    # Station scripts: share/scripts/teams/<team>/scripts/*.sh -> WORKING_DIR/<team>/scripts/*.sh
    # (XACA-0484 install layout). Only refresh if the team's station dir already exists.
    local station_src_dir="${teams_source}/${team_id}/scripts"
    local station_dst_dir="${WORKING_DIR}/${team_id}/scripts"
    if [ -d "$station_src_dir" ] && [ -d "$station_dst_dir" ]; then
      local station_src station_name station_dst
      for station_src in "$station_src_dir"/*.sh; do
        [ -f "$station_src" ] || continue
        station_name="$(basename "$station_src")"
        station_dst="${station_dst_dir}/${station_name}"
        # Refresh only station scripts that are already installed.
        [ -f "$station_dst" ] || continue
        print_info "Updating ${team_id}/scripts/${station_name}..."
        if [ "$DRY_RUN" = false ]; then
          _xaca0608_render_team_script "$station_src" "$station_dst"
          print_success "Updated ${team_id}/scripts/${station_name}"
        else
          echo "Would update: ${team_id}/scripts/${station_name}"
        fi
        updated=$((updated + 1))
      done
    fi
  done

  if [ $updated -eq 0 ]; then
    print_success "All team launch scripts up to date"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would update ${updated} team script(s)"
  else
    print_success "Updated ${updated} team script(s)"
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# Backfill mandatory-fleet teams onto ALREADY-INSTALLED machines
# (XACA-1070, subitems 004-006).
#
# THE BUG CLASS THIS CLOSES — same shape as XACA-0747 / XACA-0751 / XACA-0814,
# all cited elsewhere in this file (see update_knowledge_repo, update_knowledge_
# sync, update_connect_scripts): install-time-only provisioning never reaches a
# machine that only ever runs `brew upgrade`. A team gaining
# `"mandatory": true` in share/teams/registry.json is force-appended into the
# SETUP WIZARD's selection (bin/aiteamforge-setup.sh) and reported as a
# doctor FAULT when absent (aiteamforge-doctor.sh's check_mandatory_teams) —
# but neither of those reaches an existing install. EVERY machine in the
# fleet is already installed, so without this function the feature
# provisions on precisely zero real machines while testing green on a clean
# box. This is the third leg: the upgrade-side backfill that actually
# reaches them.
#
# SINGLE PROVISIONER, NOT A SECOND ONE. All board-creation logic (registry
# branding lookup, port allocation, team-paths.json persistence,
# connect/disconnect script rendering, persona copy, and — the part this
# function's own guard depends on — "skip stub creation if a board already
# exists") already lives in install-team.sh. This function's ONLY job is
# deciding WHICH mandatory teams still need that call, then delegating the
# entire provisioning act to install-team.sh as a full subprocess — the
# exact invocation shape bin/aiteamforge-setup.sh's own team-provisioning
# loop uses (`AITEAMFORGE_DIR="${INSTALL_DIR}" bash
# "${INSTALLERS_DIR}/install-team.sh" "$team_id" --install-dir
# "${INSTALL_DIR}"`). It deliberately does NOT reimplement board creation,
# port allocation, or connect-script rendering itself.
#
# XACA-1163 (KNOWN UPSTREAM ISSUE, NOT FIXED HERE): board.json's `series`
# field is read as the item-id prefix at runtime, but install-team.sh writes
# the team's Trek-series abbreviation into it instead — a real, separate bug
# in the shared provisioner. This function does not work around it by
# hand-rolling board creation here; that would fork a second provisioner
# that silently drifts from install-team.sh the next time either one
# changes. It will simply become correct, for free, once XACA-1163 lands.
#
# IDEMPOTENCY / NEVER-CLOBBER GUARD (subitem 005) — WHY THIS DOES NOT CALL
# atf_team_provisioned():
#   atf_team_provisioned() (libexec/lib/mandatory-teams.sh) requires BOTH
#   (1) membership in get_configured_teams() — which reads `.teams[]` from
#   ${WORKING_DIR}/.aiteamforge-config, a file written EXACTLY ONCE, by
#   bin/aiteamforge-setup.sh's interactive wizard run — AND (2) a real
#   on-disk board file. install-team.sh itself NEVER writes `.teams[]`
#   (only the wizard does), so a team provisioned purely by THIS backfill
#   can never satisfy criterion (1) — atf_team_provisioned() would report
#   "not provisioned" for it FOREVER, on every future upgrade, even
#   immediately after this function successfully created its board. Gating
#   the skip-vs-provision decision on that check would defeat subitem 005's
#   entire purpose: instead of a no-op, every upgrade would re-invoke the
#   full installer for every mandatory team, forever.
#
#   Rather than duplicate criterion (1), this function checks ONLY the
#   on-disk-evidence half directly — mirroring atf_team_provisioned()'s own
#   stronger criterion exactly (same helper, aiteamforge_team_kanban_dir(),
#   same "does a real *-board.json file exist" evidence standard) but
#   without the .aiteamforge-config membership test that this code path can
#   never satisfy. That on-disk board file is also the ONLY guarantee that
#   actually matters for "never overwrite a live board": it is checked
#   BEFORE install-team.sh is ever invoked, and a real board found here
#   means we never call the installer at all for that team on this run —
#   the board that holds this host's only copy of its incident history is
#   never touched a second time. (aiteamforge-doctor.sh's own
#   check_mandatory_teams, and XACA-1071's kb-spacedock, still correctly use
#   atf_team_provisioned() for their own purposes — this is not a claim
#   that helper is wrong, only that its .aiteamforge-config half doesn't fit
#   THIS call site's specific skip-vs-provision decision.)
#
# CONNECT-SCRIPT REGENERATION (subitem 006): install-team.sh's full
# (non-`--connect-only`) path already renders `${TEAM_ID}-connect.sh` /
# `-disconnect.sh` unconditionally as part of a normal install — so the
# first time this function provisions a mandatory team, its connect script
# is created in that same call, for free. Ongoing refreshes on every later
# upgrade (e.g. after a future XACA-0814-style connect-script generator fix
# ships) are then already handled by update_connect_scripts() further down
# this run's call sequence, via its own "Source (c)" team-paths.json scan
# (XACA-0862 subitem 005) — install-team.sh's persist step writes this
# team's team-paths.json entry on the very same call, which is exactly what
# that source scans for. This function is placed BEFORE update_connect_scripts
# in the run sequence below specifically so a newly-backfilled team is
# picked up in the SAME upgrade pass rather than lagging one run behind.
# Per subitem 006's instruction, this function does NOT call
# `install-team.sh --connect-only` itself and does NOT render any script
# content directly — update_connect_scripts is already the single, tested
# owner of that rendering path, and a second call here would just be a
# redundant, competing invocation of the exact same delegation.
#
# FAIL-SOFT, LIKE EVERY OTHER update_* STEP IN THIS FILE: this runs
# unattended under the nightly auto-upgrade LaunchAgent. A single team's
# provisioning failure — or the registry being entirely unreadable — must
# never abort the rest of the upgrade.
# ─────────────────────────────────────────────────────────────────────────────

# _xaca1070_mandatory_team_has_board <team_id>
# Exit 0 when a real "*-board.json" file already exists for $1, 1 otherwise
# (including "cannot even determine the kanban dir" — a lookup failure is
# never treated as proof of absence-and-therefore-safe-to-provision; it is
# treated as "cannot verify", which correctly routes below to attempting the
# installer, exactly as if the team had never been provisioned). No stdout.
#
# XACA-1070-017: delegates to mandatory-teams.sh's atf_team_has_board() —
# the single shared definition of "does this team have a real board on
# disk", factored out because this function used to duplicate that glob
# verbatim, and two independent copies of the same evidence check is the
# drift vector that produced this ticket's worst defect (see
# atf_team_has_board()'s own header comment in libexec/lib/mandatory-teams.sh
# for the full rationale). This function's own DIFFERENT policy — no
# .aiteamforge-config membership check, unlike atf_team_provisioned() — is
# unchanged; only the board-evidence primitive moved.
#
# Falls back to the original inline glob check if atf_team_has_board isn't
# defined, mirroring this file's own `command -v` guard idiom at its other
# mandatory-teams.sh call sites (e.g. update_mandatory_teams() above). In
# normal operation this fallback is unreachable: update_mandatory_teams()
# already refuses to call this function at all unless
# `command -v atf_mandatory_teams` succeeds, and atf_team_has_board is
# defined in the same file atf_mandatory_teams is. Kept anyway so this
# function stays correct standalone, not just as-currently-called.
_xaca1070_mandatory_team_has_board() {
  local team_id="$1"
  [ -n "$team_id" ] || return 1

  if command -v atf_team_has_board >/dev/null 2>&1; then
    atf_team_has_board "$team_id"
    return $?
  fi

  command -v aiteamforge_team_kanban_dir >/dev/null 2>&1 || return 1

  local kdir
  kdir="$(aiteamforge_team_kanban_dir "$team_id" 2>/dev/null)" || return 1
  [ -n "$kdir" ] && [ -d "$kdir" ] || return 1

  # XACA-1070-029: exact-match the SPECIFIC team's own board file, mirroring
  # the fix to the primary atf_team_has_board() copy this fallback exists
  # alongside (see that function's own header comment in
  # libexec/lib/mandatory-teams.sh) -- a "*-board.json" glob here would
  # report true for ANY team sharing this directory's board files, not just
  # this one. In normal operation this whole fallback is unreachable (see
  # this function's own header comment above); kept correct anyway so it
  # cannot silently reintroduce the bug it was written alongside a fix for.
  [ -f "${kdir}/${team_id}-board.json" ]
}

# _xaca1070_add_team_to_config <team_id>
#
# XACA-1070-005 (parity gap): _xaca1070_mandatory_team_has_board() proves a
# team's BOARD exists on disk, but board evidence alone does not make
# `aiteamforge start` launch it. `get_configured_teams()` (libexec/lib/config.sh)
# — the ONLY thing `aiteamforge start` (aiteamforge-start.sh:295,371) and
# `atf_team_provisioned()` (libexec/lib/mandatory-teams.sh:251) consult — reads
# `.teams[]` from .aiteamforge-config, and that file is written EXACTLY ONCE,
# by bin/aiteamforge-setup.sh's interactive wizard (line ~1801), from
# SELECTED_TEAMS. install-team.sh (the installer THIS file's caller shells out
# to) never touches it — confirmed by grep, it only ever writes team-paths.json,
# a different file entirely. So on every already-installed machine — the whole
# reason this backfill exists — a mandatory team backfilled onto disk still has
# `aiteamforge start` skip it forever, and the doctor check this ticket adds
# reports FAULT permanently for a team that is actually sitting on disk. This
# is XACA-0747/0751/0814's exact install/upgrade parity bug class, reproduced
# inside the fix meant to close it (see this file's own header comment on
# update_mandatory_teams, and libexec/lib/common.sh:223's XACA-0799 citation).
#
# This function closes that gap: given a team id already confirmed provisioned
# (board on disk — by either branch of update_mandatory_teams' loop, freshly
# created THIS run or found already present from a prior run), add it to
# .aiteamforge-config's `.teams[]` if it is not there already, so an upgraded
# machine reaches the SAME end state a fresh install produces.
#
# NEVER RELAX atf_team_provisioned() INSTEAD. Dropping its .teams[] membership
# check would make doctor report healthy for a team `start` will never launch —
# strictly worse than a false fault. Parity with the install path is the fix;
# it is not a second definition of "provisioned".
#
# SAFETY CONTRACT (this file holds every team's real install configuration —
# corrupting it breaks `aiteamforge start` fleet-wide, which is far worse than
# Space Dock alone staying dark):
#   - Read-modify-write is ATOMIC (tempfile + os.replace), mirroring the exact
#     pattern install-team.sh already uses for team-paths.json (XACA-0463).
#   - Missing or unparseable config -> WARN AND SKIP. Never create, never
#     overwrite. A team that stays unregistered this run is retried next
#     upgrade (fail-soft, like every other update_* step in this file); a
#     corrupted config is not recoverable the same way.
#   - `.teams` key absent, or present but not a flat array of strings -> WARN
#     AND SKIP. That shape does not match anything bin/aiteamforge-setup.sh or
#     this function ever writes, so it reads as hand-edited; guessing the
#     intended shape risks corrupting it, refusing to touch it does not.
#   - Idempotent: if the team is already listed, this makes ZERO changes and
#     performs NO rewrite (verified: byte-identical file after a second run).
#   - Every other byte of the file is left untouched. Rather than parse+dump
#     the whole JSON document (which would reformat `installed_features`,
#     `team_paths`, etc. into a different style than bin/aiteamforge-setup.sh's
#     compact printf-built arrays), this edits ONLY the literal `.teams[...]`
#     text span in place. The rewritten text is re-parsed and diffed against
#     the expected result before it is allowed near disk; any mismatch aborts
#     with the original file untouched.
#
# python3 IS a hard formula dependency (Formula/aiteamforge.rb `depends_on
# "python@3"`) and this exact file already leans on it directly for
# .aiteamforge-config JSON work (see the .aiteamforge-config reader a few
# hundred lines below, "Installed instances, read from .aiteamforge-config").
# jq is ALSO a hard dependency, but is deliberately not used here: an
# add-if-absent that must preserve every unrelated byte and never touch a file
# it cannot fully validate is a poor fit for jq's own reformat-on-output
# behavior, whereas python gives us surgical text-span replacement plus a
# built-in JSON parser to validate before AND after. The `command -v python3`
# guard below is still kept — matching this file's own established
# convention of never assuming a hard dependency is unbroken on every box —
# and degrades to a warning rather than aborting the upgrade.
#
# NOTE FOR EDITORS: no apostrophes anywhere in the here-doc body below. Under
# bash 3.2 (every macOS consumer box) a here-doc nested inside $( ) is NOT
# treated as opaque, so one stray single quote opens an unterminated quote and
# the WHOLE file fails to parse — with the error reported hundreds of lines
# later, nowhere near the real cause. See XACA-0845.
_xaca1070_add_team_to_config() {
  local team_id="$1"
  [ -n "$team_id" ] || return 1

  local config_file
  config_file="$(get_config_file)"

  if [ ! -f "$config_file" ]; then
    print_warning "XACA-1070: .aiteamforge-config not found (${config_file}) — cannot register '${team_id}' in .teams[]; it will not be started by aiteamforge start until this is resolved. Not creating the file."
    return 1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    print_warning "XACA-1070: python3 not found — cannot safely update .teams[] for '${team_id}'; leaving ${config_file} untouched (will retry next upgrade)."
    return 1
  fi

  local _xaca1070_out _xaca1070_rc=0
  _xaca1070_out="$(python3 - "$config_file" "$team_id" <<'PYEOF' 2>&1
import json
import os
import re
import sys
import tempfile

config_path = sys.argv[1]
team_id = sys.argv[2]

try:
    with open(config_path, "r", encoding="utf-8") as fh:
        raw = fh.read()
except OSError as exc:
    print("could not read " + config_path + ": " + str(exc))
    sys.exit(1)

try:
    data = json.loads(raw)
except json.JSONDecodeError as exc:
    print(config_path + " is not valid JSON: " + str(exc))
    sys.exit(1)

if not isinstance(data, dict):
    print(config_path + " root is not a JSON object -- refusing to touch it")
    sys.exit(1)

teams = data.get("teams")
if teams is None:
    print("the .teams key is absent -- refusing to guess the intended shape; leaving config untouched")
    sys.exit(2)
if not isinstance(teams, list) or not all(isinstance(t, str) for t in teams):
    print("the .teams key is present but is not a flat array of strings -- refusing to touch it")
    sys.exit(2)

if team_id in teams:
    print("already present in .teams[] -- no-op")
    sys.exit(0)

# XACA-1070-019: the naive pattern.search() below used to return the FIRST
# "teams": [...] occurrence anywhere in the raw text -- which could be a
# NESTED key (e.g. an earlier {"metadata": {"teams": [...]}} block) rather
# than the real root-level .teams[] this function is meant to edit. This was
# never a corruption risk (the post-write re-parse-and-compare a few lines
# below already catches a wrong target and aborts with the file untouched --
# QA confirmed this in review), but a wrong target means the intended team
# is silently never registered and the warning repeats every upgrade until
# someone hand-fixes the config. container_depth_before() below answers
# "how many JSON containers enclose this text position", string-and-escape
# aware so a literal {, [, or "teams" appearing INSIDE a string value is
# never miscounted as real structure. Depth 1 at the start of a "teams" key
# match means it is a direct child of the root object (data is already
# confirmed a dict above); anything deeper is nested and excluded. This
# stays a text-span edit, not a JSON parse-and-redump -- it only changes
# WHICH span the existing surgical replacement targets, so every other byte
# of the file (installed_features, team_paths, etc.) is still left exactly
# as bin/aiteamforge-setup.sh formatted it.
def container_depth_before(text, pos):
    depth = 0
    in_string = False
    escape = False
    i = 0
    while i < pos:
        c = text[i]
        if in_string:
            if escape:
                escape = False
            elif c == "\\":
                escape = True
            elif c == "\"":
                in_string = False
        else:
            if c == "\"":
                in_string = True
            elif c in "{[":
                depth += 1
            elif c in "}]":
                depth -= 1
        i += 1
    return depth

pattern = re.compile("(\"teams\"\\s*:\\s*)\\[([^\\]]*)\\]")
top_level_matches = [
    candidate
    for candidate in pattern.finditer(raw)
    if container_depth_before(raw, candidate.start()) == 1
]

if len(top_level_matches) == 0:
    print("the top-level .teams key literal text could not be located (only nested/non-root occurrences found, or none at all) -- refusing to guess; leaving config untouched")
    sys.exit(3)
if len(top_level_matches) > 1:
    print("more than one top-level .teams key literal text was found -- refusing to guess which one is the real root key; leaving config untouched")
    sys.exit(3)

m = top_level_matches[0]

prefix = m.group(1)
inner = m.group(2)
new_list = teams + [team_id]

if "\n" in inner:
    lines = inner.split("\n")
    closing_indent = lines[-1] if lines and lines[-1].strip() == "" else "  "
    indent = "  "
    for line in reversed(lines):
        stripped = line.strip()
        if stripped.startswith("\""):
            indent = line[: len(line) - len(line.lstrip(" "))]
            break
    body = (",\n").join(indent + "\"" + t + "\"" for t in new_list)
    new_inner = "\n" + body + "\n" + closing_indent
else:
    parts = [p.strip() for p in inner.split(",") if p.strip()]
    parts.append("\"" + team_id + "\"")
    new_inner = ",".join(parts)

new_array_text = prefix + "[" + new_inner + "]"
new_raw = raw[: m.start()] + new_array_text + raw[m.end():]

try:
    check = json.loads(new_raw)
except json.JSONDecodeError as exc:
    print("internal error: rewritten config failed to re-parse (" + str(exc) + ") -- aborting, original left untouched")
    sys.exit(1)

if check.get("teams") != new_list:
    print("internal error: rewritten .teams[] does not match the expected result -- aborting, original left untouched")
    sys.exit(1)

target_dir = os.path.dirname(os.path.abspath(config_path)) or "."
tmp_fd, tmp_path = tempfile.mkstemp(prefix=".aiteamforge-config-xaca1070-", dir=target_dir)
try:
    with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
        f.write(new_raw)
    try:
        original_mode = os.stat(config_path).st_mode
        os.chmod(tmp_path, original_mode & 0o7777)
    except OSError:
        pass
    os.replace(tmp_path, config_path)
except Exception as exc:
    print("could not write " + config_path + ": " + str(exc))
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    sys.exit(1)

print("added to .teams[] in " + config_path)
sys.exit(0)
PYEOF
  )" || _xaca1070_rc=$?

  if [ "$_xaca1070_rc" -eq 0 ]; then
    case "$_xaca1070_out" in
      *"no-op"*) ;;  # already registered — nothing worth logging
      *) print_success "XACA-1070: registered '${team_id}' in .teams[] (${_xaca1070_out})" ;;
    esac
    return 0
  fi

  print_warning "XACA-1070: could not register '${team_id}' in ${config_file}'s .teams[] (${_xaca1070_out}). aiteamforge start will not launch it until this is resolved; config left untouched, will retry next upgrade."
  return 1
}

# _xaca1070_add_team_working_dir_to_config <team_id>
#
# PR #865 round 3 review, BLOCKING A (second symptom): _xaca1070_add_team_to_config
# above registers a backfilled mandatory team in .teams[] but has NEVER
# touched .team_paths (deliberately -- see that function's own header
# comment: it is a narrow, single-key surgical edit by design, and stays
# that way here rather than being widened). Without a .team_paths entry,
# get_kanban_dir() (libexec/lib/kanban-paths.sh) -- the .aiteamforge-config
# rail every non-Academy consumer of a team's kanban dir reads (doctor's
# board-resolution check, the kanban-helpers.sh template, statusline,
# kb-init-team, board-check, restore-helper) -- falls all the way through
# its candidate chain to the SHARED install-dir default
# (${HOME}/aiteamforge/kanban), which is not this team's board at all. The
# OTHER rail, aiteamforge_team_kanban_dir() (aiteamforge-paths.sh, backing
# atf_team_has_board() and this ticket's own doctor check), already
# resolves correctly for a backfilled team via its OVERLAY/DEFAULT_TEAMS
# tiers -- so this is the single source of truth to backfill FROM, not a
# third independent computation of "where does this team live" alongside
# the two BLOCKING A already found disagreeing.
#
# This is therefore intentionally a SEPARATE, equally narrow function
# rather than an expansion of _xaca1070_add_team_to_config: one function
# per top-level config key it edits, matching that function's own stated
# rationale for staying narrow, and keeping each edit's blast radius (and
# this file's diff, if either is ever reverted) independent of the other.
#
# SAFETY CONTRACT (identical to _xaca1070_add_team_to_config's, see its
# header comment for the full rationale -- repeated only where it differs):
#   - NEVER overwrites an existing .team_paths.<team_id> entry -- if the
#     key is already present (however it got there), this is a no-op. Only
#     a TRULY ABSENT entry is backfilled.
#   - Missing/unparseable config, missing python3, absent-or-malformed
#     .team_paths key (not a JSON object), or a working dir that could not
#     be resolved from aiteamforge_team_working_dir() -> WARN AND SKIP,
#     never create/guess/overwrite.
#   - Atomic (tempfile + os.replace), re-parsed and diffed against the
#     expected result before it is allowed near disk; any mismatch aborts
#     with the original file untouched.
#   - A depth-aware (string-and-escape-aware) scan locates the top-level
#     "team_paths": {...} object's exact span -- same container_depth_before()
#     technique _xaca1070_add_team_to_config uses for "teams", extended
#     here to find a matching CLOSING BRACE (an object, not a flat array)
#     rather than a closing bracket. Every other byte of the file,
#     including every OTHER team's .team_paths entry and the .teams[]
#     array's own formatting, is left untouched -- this only ever appends
#     one new key into that one object's existing text.
#
# NOTE FOR EDITORS: no apostrophes anywhere in the here-doc body below (see
# _xaca1070_add_team_to_config's own note above this one -- XACA-0845: a
# here-doc nested inside $( ) is NOT opaque under bash 3.2, so one stray
# single quote breaks the WHOLE file's parse, reported nowhere near here).
_xaca1070_add_team_working_dir_to_config() {
  local team_id="$1"
  [ -n "$team_id" ] || return 1

  local config_file
  config_file="$(get_config_file)"

  if [ ! -f "$config_file" ]; then
    print_warning "XACA-1070: .aiteamforge-config not found (${config_file}) -- cannot register a team_paths working_dir for '${team_id}'."
    return 1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    print_warning "XACA-1070: python3 not found -- cannot safely update .team_paths for '${team_id}'; leaving ${config_file} untouched (will retry next upgrade)."
    return 1
  fi

  if ! command -v aiteamforge_team_working_dir >/dev/null 2>&1; then
    print_warning "XACA-1070: aiteamforge_team_working_dir() unavailable -- cannot determine a working_dir to backfill for '${team_id}'; leaving .team_paths untouched (will retry next upgrade)."
    return 1
  fi

  local working_dir
  working_dir="$(aiteamforge_team_working_dir "$team_id" 2>/dev/null)" || working_dir=""
  if [ -z "$working_dir" ]; then
    print_warning "XACA-1070: could not resolve a working_dir for '${team_id}' via aiteamforge_team_working_dir() -- leaving .team_paths untouched (will retry next upgrade)."
    return 1
  fi

  local _xaca1070wd_out _xaca1070wd_rc=0
  _xaca1070wd_out="$(python3 - "$config_file" "$team_id" "$working_dir" <<'PYEOF' 2>&1
import json
import os
import re
import sys
import tempfile

config_path = sys.argv[1]
team_id = sys.argv[2]
working_dir = sys.argv[3]

try:
    with open(config_path, "r", encoding="utf-8") as fh:
        raw = fh.read()
except OSError as exc:
    print("could not read " + config_path + ": " + str(exc))
    sys.exit(1)

try:
    data = json.loads(raw)
except json.JSONDecodeError as exc:
    print(config_path + " is not valid JSON: " + str(exc))
    sys.exit(1)

if not isinstance(data, dict):
    print(config_path + " root is not a JSON object -- refusing to touch it")
    sys.exit(1)

team_paths = data.get("team_paths")
if team_paths is None:
    print("the .team_paths key is absent -- refusing to guess the intended shape; leaving config untouched")
    sys.exit(2)
if not isinstance(team_paths, dict):
    print("the .team_paths key is present but is not a JSON object -- refusing to touch it")
    sys.exit(2)

if team_id in team_paths:
    print("already present in .team_paths -- no-op")
    sys.exit(0)

def container_depth_before(text, pos):
    depth = 0
    in_string = False
    escape = False
    i = 0
    while i < pos:
        c = text[i]
        if in_string:
            if escape:
                escape = False
            elif c == chr(92):
                escape = True
            elif c == chr(34):
                in_string = False
        else:
            if c == chr(34):
                in_string = True
            elif c in "{[":
                depth += 1
            elif c in "}]":
                depth -= 1
        i += 1
    return depth

pattern = re.compile("(" + chr(34) + "team_paths" + chr(34) + "\\s*:\\s*)\\{")
top_level_matches = [
    candidate
    for candidate in pattern.finditer(raw)
    if container_depth_before(raw, candidate.start()) == 1
]

if len(top_level_matches) == 0:
    print("the top-level .team_paths key literal text could not be located -- refusing to guess; leaving config untouched")
    sys.exit(3)
if len(top_level_matches) > 1:
    print("more than one top-level .team_paths key literal text was found -- refusing to guess which one is real; leaving config untouched")
    sys.exit(3)

m = top_level_matches[0]
start_brace = m.end() - 1

depth = 0
in_string = False
escape = False
i = start_brace
end_brace = None
while i < len(raw):
    c = raw[i]
    if in_string:
        if escape:
            escape = False
        elif c == chr(92):
            escape = True
        elif c == chr(34):
            in_string = False
    else:
        if c == chr(34):
            in_string = True
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                end_brace = i
                break
    i += 1

if end_brace is None:
    print("could not find the matching closing brace for .team_paths -- refusing to guess; leaving config untouched")
    sys.exit(3)

inner = raw[start_brace + 1:end_brace]
new_entry = json.dumps(team_id) + ": {" + json.dumps("working_dir") + ": " + json.dumps(working_dir) + "}"

if inner.strip() == "":
    new_inner = new_entry
else:
    new_inner = inner.rstrip() + "," + new_entry

new_raw = raw[:start_brace + 1] + new_inner + raw[end_brace:]

try:
    check = json.loads(new_raw)
except json.JSONDecodeError as exc:
    print("internal error: rewritten config failed to re-parse (" + str(exc) + ") -- aborting, original left untouched")
    sys.exit(1)

check_tp = check.get("team_paths") or {}
if check_tp.get(team_id, {}).get("working_dir") != working_dir:
    print("internal error: rewritten .team_paths entry does not match the expected result -- aborting, original left untouched")
    sys.exit(1)

other_before = {k: v for k, v in data.items() if k != "team_paths"}
other_after = {k: v for k, v in check.items() if k != "team_paths"}
if other_before != other_after:
    print("internal error: rewrite changed a key outside .team_paths -- aborting, original left untouched")
    sys.exit(1)

tp_before = {k: v for k, v in team_paths.items() if k != team_id}
tp_after = {k: v for k, v in check_tp.items() if k != team_id}
if tp_before != tp_after:
    print("internal error: rewrite changed an existing .team_paths entry -- aborting, original left untouched")
    sys.exit(1)

target_dir = os.path.dirname(os.path.abspath(config_path)) or "."
tmp_fd, tmp_path = tempfile.mkstemp(prefix=".aiteamforge-config-xaca1070wd-", dir=target_dir)
try:
    with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
        f.write(new_raw)
    try:
        original_mode = os.stat(config_path).st_mode
        os.chmod(tmp_path, original_mode & 0o7777)
    except OSError:
        pass
    os.replace(tmp_path, config_path)
except Exception as exc:
    print("could not write " + config_path + ": " + str(exc))
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    sys.exit(1)

print("added team_paths." + team_id + ".working_dir=" + working_dir + " to " + config_path)
sys.exit(0)
PYEOF
  )" || _xaca1070wd_rc=$?

  if [ "$_xaca1070wd_rc" -eq 0 ]; then
    case "$_xaca1070wd_out" in
      *"no-op"*) ;;  # already registered — nothing worth logging
      *) print_success "XACA-1070: ${_xaca1070wd_out}" ;;
    esac
    return 0
  fi

  print_warning "XACA-1070: could not register a .team_paths working_dir for '${team_id}' (${_xaca1070wd_out}). get_kanban_dir() will fall back to the shared install-dir default until this is resolved; will retry next upgrade."
  return 1
}

update_mandatory_teams() {
  print_section "Backfilling Mandatory Fleet Teams"

  if ! command -v atf_mandatory_teams >/dev/null 2>&1; then
    print_warning "mandatory-teams.sh not available — skipping mandatory-team backfill (XACA-1070)"
    return 0
  fi

  # `|| _mand_rc=$?` (not a bare `local x=$(cmd)`, which always discards the
  # command substitution's exit status) survives this script's `set -eo
  # pipefail` without losing the real return code we need to branch on next.
  local mandatory_teams _mand_rc=0
  mandatory_teams="$(atf_mandatory_teams)" || _mand_rc=$?

  if [ "$_mand_rc" -ne 0 ]; then
    # registry.json unreadable/unparseable — a FAULT, not "nothing to
    # backfill". atf_mandatory_teams() already wrote a diagnostic to stderr.
    # Fail-soft here (like every other update_* step) so an unattended
    # nightly upgrade never aborts on it — but say so loudly rather than
    # silently collapsing this into the empty-mandatory-set case, which is
    # the exact conflation XACA-1070 exists to prevent.
    print_warning "Could not determine mandatory teams (registry.json missing/unparseable) — skipping backfill this run; see stderr diagnostic above. 'aiteamforge doctor' will also flag this."
    return 0
  fi

  if [ -z "$mandatory_teams" ]; then
    # A registry with no mandatory-flagged entry is a legitimate state, not a
    # fault: clean no-op, not a warning. Reachable on a consumer pinned to a
    # formula tag cut before XACA-1070's activation declared `spacedock`.
    print_success "No mandatory teams declared — nothing to backfill"
    return 0
  fi

  local installer="${LIBEXEC_DIR}/installers/install-team.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-team.sh not found ($installer) — skipping mandatory-team backfill"
    return 0
  fi

  local team provisioned=0 created=0 failed=0
  while IFS= read -r team; do
    [ -n "$team" ] || continue

    if _xaca1070_mandatory_team_has_board "$team"; then
      # Board already exists on disk — NO-OP. Never call install-team.sh for
      # this team again; that is the entire non-clobber guarantee subitem
      # 005 exists to provide (a real board is this host's only copy of its
      # incident history and is not backed by git).
      print_info "Mandatory team '${team}' already provisioned — skipping (no-op)"
      provisioned=$((provisioned + 1))
      # XACA-1070-005: a team can have a real on-disk board from a PRIOR
      # backfill run (before this .teams[] registration existed) and still be
      # missing from .aiteamforge-config — exactly the parity gap this
      # subitem fixes. Check/register on every run, not only at creation
      # time, so an already-provisioned-but-unregistered team is healed the
      # very next upgrade rather than staying dark forever. Idempotent and
      # fail-soft — never blocks the rest of this loop.
      if [ "$DRY_RUN" != true ]; then
        _xaca1070_add_team_to_config "$team" || true
        # BLOCKING A (second symptom): same idempotent healing as .teams[]
        # above, for .team_paths -- a team backfilled before this function
        # existed (or on an earlier tap version) can be missing its
        # working_dir entry indefinitely otherwise. Never overwrites an
        # existing entry (see that function's own header comment).
        _xaca1070_add_team_working_dir_to_config "$team" || true
      fi
      continue
    fi

    if [ "$DRY_RUN" = true ]; then
      echo "Would provision mandatory team '${team}' (not yet present on this machine)"
      created=$((created + 1))
      continue
    fi

    print_info "Provisioning mandatory team '${team}' (not yet present on this machine)..."
    # Full SUBPROCESS (not sourced) — install-team.sh runs under `set -euo
    # pipefail`; a fresh interpreter fully isolates that from this script's
    # `set -eo` (no -u, see top of file), same rationale as
    # update_connect_scripts' installer invocation below. `</dev/null` keeps
    # an unattended nightly-upgrade run from having a stray prompt silently
    # swallow the rest of this loop's remaining teams (XACA-0845-012
    # documents the identical hazard for the connect-script sweep).
    if ( AITEAMFORGE_DIR="${WORKING_DIR}" bash "$installer" "$team" --install-dir "${WORKING_DIR}" </dev/null 2>&1 | sed 's/^/    /' ); then
      print_success "Provisioned mandatory team '${team}'"
      created=$((created + 1))
      # XACA-1070-005: install-team.sh (just run above) never writes
      # .aiteamforge-config's .teams[] — only bin/aiteamforge-setup.sh's
      # wizard does, once, at original install time. Without this, a
      # mandatory team backfilled onto an already-installed machine gets a
      # real board but `aiteamforge start` never launches it (it gates on
      # .teams[] — see this function's own header comment). Fail-soft: a
      # registration failure here does not undo the successful provision or
      # abort the loop; it retries next upgrade.
      _xaca1070_add_team_to_config "$team" || true
      # BLOCKING A (second symptom): install-team.sh (just run above) also
      # never writes .aiteamforge-config's .team_paths -- only
      # bin/aiteamforge-setup.sh's wizard does, once, at original install
      # time. Without this, get_kanban_dir() (the .aiteamforge-config rail
      # every non-Academy consumer reads) falls through to the shared
      # install-dir default instead of this team's real board, exactly the
      # "two rails disagree" defect this ticket's PR #865 round 3 review
      # found. Sourced from aiteamforge_team_working_dir() -- the rail that
      # already resolves correctly for this team -- not re-derived here.
      _xaca1070_add_team_working_dir_to_config "$team" || true
    else
      print_warning "Failed to provision mandatory team '${team}' (continuing; non-fatal — will retry next upgrade)"
      failed=$((failed + 1))
    fi
  done <<EOF
$mandatory_teams
EOF

  if [ "$DRY_RUN" = true ]; then
    if [ "$created" -eq 0 ]; then
      print_success "All mandatory teams already provisioned"
    else
      print_success "Would provision ${created} mandatory team(s)"
    fi
  elif [ $((created + failed)) -eq 0 ]; then
    print_success "All mandatory teams already provisioned (${provisioned} up to date)"
  elif [ "$failed" -gt 0 ]; then
    print_warning "Provisioned ${created} mandatory team(s); ${failed} failed (non-fatal)"
  else
    print_success "Provisioned ${created} mandatory team(s)"
  fi
  return 0
}

# Read a team conf's parameterisation flags (XACA-0834).
#
# Emits "<TEAM_HAS_PROJECTS>|<TEAM_REQUIRES_CLIENT_ID>" on stdout, defaulting
# either to "false" when the conf omits it (matching compute_instance_id()'s
# own treatment of unset flags).
#
# The conf is sourced inside a SUBSHELL so its assignments (TEAM_ID,
# TEAM_WORKING_DIR, TEAM_LCARS_PORT, ...) can never leak into the upgrade
# process — this file runs a long sequence of other update_* steps that must
# not observe a team conf's variables. `set +eo pipefail` inside the subshell
# keeps a malformed conf from aborting the upgrade under the file's `set -eo`;
# a conf that fails to source yields the "false|false" default, which routes
# the instance to the "template takes no parameters" branch and — for a
# genuinely parameterised instance — produces a visible skip warning rather
# than a silently wrong installer invocation.
_connect_script_team_flags() {
  (
    set +eo pipefail
    TEAM_HAS_PROJECTS=""
    TEAM_REQUIRES_CLIENT_ID=""
    # shellcheck disable=SC1090
    . "$1" >/dev/null 2>&1
    printf '%s|%s' "${TEAM_HAS_PROJECTS:-false}" "${TEAM_REQUIRES_CLIENT_ID:-false}"
  ) || printf 'false|false'
}

# Refresh per-team connect/disconnect cockpit scripts on upgrade (XACA-0814,
# instance-id recovery reworked in XACA-0834).
#
# BUGFIX XACA-0814: install-time-only provisioning — same bug class as the
# XACA-0608 / XACA-0673 / XACA-0751 gaps documented above this in the file
# (K113: "install path grows a step, upgrade path never learns about it").
# install-team.sh --connect-only renders ${INSTANCE_ID}-connect.sh and
# ${INSTANCE_ID}-disconnect.sh into WORKING_DIR, but ONLY at `aiteamforge
# setup` time — bin/aiteamforge-setup.sh's cockpit-mode pass (~line 1420) and
# its full-mode "render remaining teams" pass (~line 1394) are the ONLY call
# sites. The upgrade run-sequence never re-ran that step, so XACA-0785's fix
# to the connect-script generator itself shipped in a release but never
# reached a machine that had ALREADY installed under the broken generator —
# `aiteamforge upgrade` bumped every other component and left the stale,
# pre-XACA-0785 connect/disconnect scripts in place, untouched, forever, on
# every consumer box that installed before the fix landed. This function
# closes that gap the same way update_team_scripts / update_runtime_helpers
# close their equivalents: a self-maintaining, refresh-only sweep, delegated
# entirely to install-team.sh --connect-only so INSTANCE_ID computation
# (including the finance/medical/legal/freelance project-augmented instance-id
# path, XACA-0485) is never duplicated here.
#
# Design:
#   • Enumerate ${FRAMEWORK_DIR}/share/teams/*.conf — the same source list
#     install-team.sh itself derives team ids from, and the same list
#     bin/aiteamforge-setup.sh's cockpit pass iterates (mirror the
#     authoritative reference exactly, don't reinvent team discovery).
#     Parametric/umbrella teams with no .conf (DNS, MainEvent) are naturally
#     excluded here, and install-team.sh's own CONNECT_ONLY branch additionally
#     no-ops for parametric teams regardless (see install-team.sh's parametric
#     comments near its connect/disconnect generation) — belt and suspenders,
#     not a reimplementation of that skip logic.
#   • Refresh-only guard, driven by the RENDERED FILES (XACA-0834): iterate
#     "${WORKING_DIR}"/*-connect.sh and RECOVER the instance id by stripping the
#     "-connect.sh" suffix. install-team.sh writes exactly "${INSTANCE_ID}-connect.sh",
#     so the filename IS this box's record of which instance it installed —
#     recover that record rather than re-deriving it.
#
#     This function previously iterated team CONFIGS, detected installedness
#     with an unanchored "${team_id}*-connect.sh" glob, and then re-rendered
#     using the BARE team id — discarding the very instance shape the glob had
#     just matched. Three defects followed (XACA-0834):
#       - install-team.sh resolves a bare parameterised id through
#         TEAM_DEFAULT_PROJECT, so an installed "finance-work" was re-rendered
#         as "finance-personal": a cockpit script this machine never installed,
#         while the real one stayed stale. Not a no-op — active mis-materialisation.
#       - "freelance" sets TEAM_REQUIRES_CLIENT_ID=true with NO client default,
#         so the bare call could not resolve an instance id at all and its
#         connect scripts were never refreshed (the fail-soft branch below
#         swallowed the error on the TTY-less nightly LaunchAgent run; on an
#         interactive run install-team.sh would instead PROMPT for a client id
#         mid-upgrade). Passing --client explicitly retires both behaviours.
#       - the unanchored glob could false-match a longer team id sharing the
#         prefix (a "med" template matching "medical-general-connect.sh").
#         Iterating filenames makes this structurally impossible: we never glob
#         on a team id at all, so there is no prefix to collide. No hardened
#         "${team_id}*" glob remains.
#
#     A team whose connect script was never rendered on this machine (never
#     installed, or opted out) is still skipped — upgrade must never materialise
#     cockpit scripts for a team this box didn't set up. That guarantee now
#     comes from only ever refreshing files that already exist. The recovered
#     instance is still validated against the shipped team configs, using
#     ANCHORED shapes only ("<team>" exactly, or "<team>-<rest>"), so a stray
#     file cannot drive an installer invocation. Guard each glob candidate with
#     `[ -f "$f" ]` so the loop is safe whether or not nullglob is set.
#   • Instance decomposition is the exact inverse of install-team.sh's
#     compute_instance_id() (XACA-0460-008 / XACA-0485). That function emits:
#       TEAM_HAS_PROJECTS=false                     -> "<team>"
#       TEAM_HAS_PROJECTS=true, no client required  -> "<team>-<project>"
#       TEAM_HAS_PROJECTS=true, client required     -> "<team>-<client>-<project>"
#     Components are validated against ^[a-z0-9_]+$ — they never contain a
#     dash — so once the team id is known the remainder splits unambiguously.
#     Because a bare team id may itself contain a dash, matching prefers the
#     LONGEST matching template id (an exact match therefore always wins).
#   • Delegate the actual render to install-team.sh --connect-only in an
#     isolated `bash` SUBPROCESS (not `source`) — exactly like the setup
#     wizard's own cockpit loop (bin/aiteamforge-setup.sh's
#     `AITEAMFORGE_DIR="${INSTALL_DIR}" bash "${INSTALLERS_DIR}/install-team.sh"
#     "$_ct" --connect-only --install-dir "${INSTALL_DIR}"`). A full subprocess
#     fully isolates install-team.sh's `set -euo pipefail` from this script's
#     `set -eo` (no -u, see top of file) — `set -u` can never leak into the
#     upgrade the way it could if this were sourced (contrast
#     update_knowledge_repo/update_knowledge_sync above, which DO source
#     install-kanban.sh and need the subshell-with-option-change trick because
#     of that; install-team.sh's own CONNECT-ONLY EARLY EXIT block is written
#     to be invoked by a fresh interpreter, not sourced into a caller).
#   • Fail-soft: a single team's render failure never aborts the upgrade —
#     this runs unattended under the nightly auto-upgrade LaunchAgent.
#     `set -eo pipefail` is active at the top of this file, so the
#     `if ( ... | sed ... ); then` construct below correctly observes
#     install-team.sh's own exit status through the pipe.
#   • DRY_RUN-aware: prints what would be refreshed without invoking the
#     installer.
#   • XACA-0862 subitem 005: a THIRD work-list source was added — team-paths.json
#     registry entries whose recorded working_dir exists on disk. Sources (a)
#     and (b) both had a common blind spot: an instance registered on this box
#     AFTER its one .aiteamforge-config-writing setup run (e.g. a second
#     parametric project added later via install-team.sh directly) is visible
#     to neither, so its connect script — even though a template for it ships —
#     never gets created, ever. See the "Source (c)" comment block inside the
#     function for the full contract and why this differs from the team-paths.json
#     membership approach XACA-0845-008 already tried and reverted. dns and
#     mainevent remain deliberately unmaterialised (see that comment and the
#     XACA-0862 plan doc's "Cause B" section) — not an oversight, a scoped-out
#     decision pending real DNS-team agent/session data this ticket doesn't have.
#
# XACA-0862-020: ids that are PERMANENTLY, INTENTIONALLY scoped out (no
# shipped team template exists and none is planned — see the comment above
# and the XACA-0862 plan doc's "Cause B" section). Such an id still ships a
# real working_dir, so source (c) still legitimately recovers it as a
# work-list candidate — that recovery is correct and must not change — but it
# can never resolve to a template, so it is skipped downstream on EVERY
# unattended nightly upgrade, forever. A recurring print_warning for a defect
# that will never be fixed (because there is nothing to fix) trains operators
# to tune out the exact channel that also reports a genuinely broken or
# unrecognised instance. Downgrade the message to print_info (still visible,
# just not counted as a warning) and exclude it from the `skipped` tally that
# drives the final "Skipped N unrecognised..." summary line. Add an id here
# ONLY for a similarly permanent, deliberate exclusion — never for an
# instance that might legitimately be missing a template by mistake; an
# unrecognised id NOT on this list still warns and counts exactly as before.
_xaca0862_020_known_scoped_out_ids() {
  # XACA-2015: retired team definitions (ids reserved, never re-materialized).
  cat <<'EOF'
dns
ios
android
firebase
mainevent
mainevent-dev-team
mainevent-maineventapp-ios
mainevent-maineventapp-android
mainevent-maineventapp-functions
mainevent-maineventwrapper-ios
EOF
}

_xaca0862_020_is_known_scoped_out() {
  local id="$1" known
  while IFS= read -r known; do
    [ -z "$known" ] && continue
    [ "$id" = "$known" ] && return 0
  done <<EOF
$(_xaca0862_020_known_scoped_out_ids)
EOF
  return 1
}

update_connect_scripts() {
  print_section "Updating Team Connect/Disconnect Scripts"

  local teams_conf_dir="${FRAMEWORK_DIR}/share/teams"
  local installer="${LIBEXEC_DIR}/installers/install-team.sh"

  if [ ! -d "$teams_conf_dir" ]; then
    print_warning "Team configs not found ($teams_conf_dir) — skipping connect-script refresh"
    return 0
  fi
  if [ ! -f "$installer" ]; then
    print_warning "install-team.sh not found ($installer) — skipping connect-script refresh"
    return 0
  fi

  local updated=0
  local failed=0
  local skipped=0
  local f base instance_id conf team_id best_team best_conf remainder
  local flags has_projects requires_client client project
  local -a install_args

  # ── Build the work list: a UNION of two sources (XACA-0845) ──────────────
  #   (a) *-connect.sh files already on disk — the XACA-0834 behaviour;
  #   (b) instances this box actually INSTALLED, read from the install's own
  #       .aiteamforge-config `.teams[]`.
  #
  # Why (b) had to be added: (a) alone can only ever REFRESH a script that
  # already exists. It can never CREATE a missing one, so an instance that is
  # live but scriptless stays scriptless through every upgrade, forever, while
  # orphaned scripts for instances nobody runs get refreshed on each pass. That
  # is the exact state XACA-0845 found: two live parametric instances with no
  # connect script, alongside refreshed orphans for conf-default instances.
  #
  # WHY NOT team-paths.json (XACA-0845-008). The first cut of this union ALSO
  # read the registry at ~/.aiteamforge/team-paths.json `.teams`, on the stated
  # premise that "registry membership is affirmative PROOF of setup". That
  # premise is false, and it broke the very guarantee the union was meant to
  # preserve. team-paths.json is written by aiteamforge-team-paths-wizard.py,
  # which (1) prompts "Enable <team>?" with the default answer YES for every
  # catalogued team, (2) under --accept-defaults writes DEFAULT_TEAMS verbatim
  # with no prompt at all, and (3) unconditionally re-adds every ALIAS_TEAMS
  # entry after the prompt loop. That catalogue ships 16 instances (academy,
  # android, command, dns, finance-personal, firebase, ios, legal-coparenting,
  # the mainevent set, medical-general). So a box that installed ios ALONE
  # would have had connect scripts materialised for academy, android, command,
  # firebase, finance-personal, legal-coparenting and medical-general — teams
  # it never set up. Worse, the file need not have been authored deliberately
  # at all: aiteamforge_team_lcars_port() MATERIALIZES a default registry on
  # its first lookup (see the read-only note in aiteamforge-status.sh), so a
  # full 16-team registry can exist on a box where setup never ran.
  #
  # .aiteamforge-config IS proof. bin/aiteamforge-setup.sh writes `.teams[]`
  # from SELECTED_TEAMS, and writes it AFTER the loop that runs install-team.sh
  # for each of those teams — a team reaches that array only by being chosen
  # and surviving install-time validation (which can also remove it again).
  # Cockpit installs deliberately record an EMPTY `.teams[]` and are covered
  # entirely by source (a), i.e. exactly their pre-XACA-0845 behaviour.
  #
  # Neither remaining source globs a team id or invents an instance; both yield
  # concrete instance ids that are still validated against the shipped team
  # confs below, and anything unrecognised is skipped, not guessed at.
  local work_list=""
  local _install_config="${WORKING_DIR}/.aiteamforge-config"
  local _reg_instances=""

  for f in "${WORKING_DIR}"/*-connect.sh; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    # Recover the instance id: the exact inverse of install-team.sh's
    # "${INSTANCE_ID}-connect.sh" filename composition.
    instance_id="${base%-connect.sh}"
    if [ -z "$instance_id" ]; then
      print_warning "Skipping ${base} — empty instance id after suffix-stripping"
      skipped=$((skipped + 1))
      continue
    fi
    work_list="${work_list}${instance_id}"$'\n'
  done

  # Installed instances, read from .aiteamforge-config. Read with python3 —
  # a hard dependency of the installer this function drives — and fail soft:
  # a missing or malformed config must degrade to the on-disk-only work list
  # (the pre-XACA-0845 behaviour), never abort an unattended nightly upgrade.
  #
  # NOTE FOR EDITORS: no apostrophes anywhere in the here-doc body below. Under
  # bash 3.2 (every macOS consumer box) a here-doc nested inside $( ) is NOT
  # treated as opaque, so one stray single quote opens an unterminated quote and
  # the WHOLE file fails to parse — with the error reported hundreds of lines
  # later, nowhere near the real cause. See XACA-0845.
  if command -v python3 >/dev/null 2>&1; then
    _reg_instances="$(python3 - "$_install_config" <<'PYEOF' 2>/dev/null || true
import json, sys

out = []

# .aiteamforge-config: .teams[] holds BASE ids; .team_paths.<base>.project_id
# carries the project, and .team_paths.<base>.client_id the client, for
# parameterised installs. Compose the instance id EXACTLY the way
# compute_instance_id() in install-team.sh does, lowercasing each component:
#
#     no project                  -> "<base>"
#     project, no client          -> "<base>-<project>"
#     project + client            -> "<base>-<client>-<project>"
#
# XACA-0845-015: the client component was missing here, and its absence was a
# REGRESSION relative to the pre-XACA-0845-008 code. That version took the whole
# instance id straight from the team-paths.json KEY, so it never had to compose
# anything and never lost a component. Moving the authoritative signal to
# .aiteamforge-config was correct (registry membership is not proof of setup)
# but it made composition this code paragraph responsibility, and the client was
# dropped. freelance is the only TEAM_REQUIRES_CLIENT_ID template that ships, so
# a freelance box composed "freelance-<project>", which the decomposition below
# then rejected outright with "cannot split <project> into <client>-<project>".
# Net effect: nothing was created, so a live-but-scriptless freelance instance
# was UNHEALABLE — the exact bug class this union exists to fix — and every
# upgrade printed a spurious warning about it.
#
# Ordering is load-bearing: client comes BEFORE project, matching
# compute_instance_id() and therefore matching the decomposition below, which
# splits the remainder on the FIRST dash into <client>-<project>.
#
# setup writes client_id only when BOTH a client and a project are present
# (bin/aiteamforge-setup.sh team_paths writer), so a client without a project is
# not a shape this file can emit; treat it as project-less and fall through to
# the bare base rather than inventing a component.
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    paths = cfg.get("team_paths", {}) or {}
    for base in cfg.get("teams", []) or []:
        base = str(base)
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

for i in out:
    if i:
        print(i)
PYEOF
)"
  fi

  if [ -n "$_reg_instances" ]; then
    work_list="${work_list}${_reg_instances}"$'\n'
  fi

  # ── Source (c): team-paths.json REGISTRY entries whose recorded working_dir
  # exists on disk (XACA-0862 subitem 005) ──────────────────────────────────
  #
  # THE GAP THIS CLOSES. Source (b) can only see instances that were part of
  # THIS box's ONE bin/aiteamforge-setup.sh run (.aiteamforge-config `.teams[]`
  # is written once, from that run's SELECTED_TEAMS, and never updated again).
  # A parametric instance added to a box AFTER initial setup — a second
  # project registered by re-running install-team.sh directly, or via the
  # team-paths wizard — reaches team-paths.json (install-team.sh's XACA-0463
  # persist step runs on every full install) but never touches
  # .aiteamforge-config. Neither (a) nor (b) can ever see it, so its connect
  # script stays missing through every future upgrade, forever. This was the
  # live XACA-0862 field gap on M4 Mini: legal-coparenting and medical-general
  # were both registered, both had shipped confs, both had a real working_dir
  # on disk — and both were permanently invisible to this function before this
  # source existed.
  #
  # WHY THIS IS NOT THE REJECTED XACA-0845-008 APPROACH (see the comment
  # above source (b)). That attempt trusted bare KEY PRESENCE in
  # team-paths.json as proof of setup and was reverted specifically because
  # aiteamforge-team-paths-wizard.py can write an entry for a team NEVER
  # installed: interactively, its "'<path>' does not exist on disk — Use this
  # path anyway?" prompt defaults YES; under --accept-defaults it writes
  # DEFAULT_TEAMS verbatim with no existence check at all. Bare membership is
  # still not proof. This source adds a narrower gate: the instance's
  # recorded working_dir must exist as a real directory on THIS box.
  # install-team.sh's own team-paths.json persist step runs only on full
  # installs, after mkdir -p'ing the working/kanban dir — so a genuinely
  # installed instance's working_dir is guaranteed present, while a
  # wizard-catalogued-but-never-installed entry (or a stale entry surviving a
  # manual directory removal) is not. mainevent needs no special case: its
  # registry entry, on the rare box where one exists, carries the literal
  # sentinel string "null" as working_dir (XACA-0727 — mainevent is
  # deliberately board-less), which fails the directory test the same as any
  # other absent path.
  #
  # XACA-0862-021: working_dir isdir() ALONE is still not airtight.
  # --accept-defaults (see above) writes every DEFAULT_TEAMS working_dir
  # VERBATIM with no existence check at all — so a never-installed team whose
  # CATALOG-DEFAULT path merely happens to already exist on this box (e.g. a
  # directory created for an unrelated reason, or one surviving a manual
  # uninstall) satisfies isdir(working_dir) and would be wrongly materialised
  # — the XACA-0845-008 failure mode in reduced form, just narrower. Require
  # kanban_dir to ALSO exist as a real directory. install-team.sh's persist
  # step writes kanban_dir ONLY as part of a genuine install, and that same
  # install unconditionally `mkdir -p`s it before team-paths.json is ever
  # written — a bare pre-existing/coincidental working_dir will essentially
  # never also happen to already contain a "kanban" subdirectory. This is
  # deliberately a directory check, not a check for the exact
  # "<instance_id>-board.json" filename: install-team.sh may skip writing
  # that specific file when a profile-scoped canonical board already exists
  # elsewhere (see its "Skipping stub: profile-scoped canonical board already
  # exists" path), but it always creates kanban_dir itself first, so that
  # directory's existence is the reliable genuine-install signal, not the
  # board file's.
  #
  # Like (a) and (b), this yields concrete instance ids only — never a glob —
  # and every id is still validated below against the shipped team confs
  # using the same ANCHORED shapes, so an unrecognised or malformed id is
  # skipped, not guessed at. dns and mainevent are exactly this case: dns has
  # a real working_dir but ships no share/teams/dns.conf (it isn't even in
  # share/teams/registry.json's installable catalog — a separate, deliberate
  # gap this ticket does NOT close; see XACA-0862 plan doc "Cause B" and the
  # note atop this function). A dns entry surfaced by this source is
  # therefore skipped downstream with a "no team template matches" warning,
  # exactly like any other id this box has no template for — never silently
  # dropped, never guessed at.
  local _tp_reg_file="${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}"
  local _tp_instances=""
  if [ -f "$_tp_reg_file" ] && command -v python3 >/dev/null 2>&1; then
    _tp_instances="$(python3 - "$_tp_reg_file" <<'PYEOF' 2>/dev/null || true
import json, os, sys

out = []
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    teams = cfg.get("teams", {}) or {}
    if isinstance(teams, dict):
        for instance_id, entry in teams.items():
            if not isinstance(entry, dict):
                continue
            wd = entry.get("working_dir")
            if not wd or not isinstance(wd, str):
                continue
            if not os.path.isdir(wd):
                continue
            # XACA-0862-021: working_dir isdir() alone is satisfiable by a
            # never-installed team whose CATALOG-DEFAULT path coincidentally
            # exists (see the comment block above this source) — require
            # kanban_dir to ALSO exist as a real directory. A genuine install
            # always mkdir -p s it before team-paths.json is ever written; a
            # bare coincidental working_dir essentially never already
            # contains one.
            kd = entry.get("kanban_dir")
            if not kd or not isinstance(kd, str):
                continue
            if not os.path.isdir(kd):
                continue
            out.append(str(instance_id))
except Exception:
    pass

for i in out:
    if i:
        print(i)
PYEOF
)"
  fi

  if [ -n "$_tp_instances" ]; then
    work_list="${work_list}${_tp_instances}"$'\n'
  fi

  # ── Source (d): EVERY shipped team template (XACA-1871) ─────────────────
  #
  # Sources (a)-(c) only ever cover teams this box HOSTS (or once had a script
  # for). A cockpit script is the other half: it is how this box reaches a
  # team hosted somewhere else, so every machine needs one for every template,
  # hosted locally or not (field case: freelance lives only on M4Mini, so
  # ai-sol had no freelance-connect.sh and `freelance-connect.sh <host> ...`
  # was "no such file"). Each template id goes in BARE: install-team.sh's
  # --connect-only renders a team-scoped pair for a bare parameterised id
  # without naming an instance and without allocating a port or touching
  # team-paths.json / lcars-ports (XACA-1871), so this source cannot make a box
  # look like any team's host (XACA-1063 / XACA-1857).
  #
  # The ids are the conf basenames themselves, so every one matches its own
  # template below; nothing is globbed into existence beyond the shipped set.
  local _tpl_conf
  for _tpl_conf in "$teams_conf_dir"/*.conf; do
    [ -f "$_tpl_conf" ] || continue
    work_list="${work_list}$(basename "$_tpl_conf" .conf)"$'\n'
  done

  # De-duplicate, preserving first-seen order, and drop blank lines.
  work_list="$(printf '%s' "$work_list" | awk 'NF && !seen[$0]++')"

  # XACA-1871: render ONCE PER TEMPLATE. The script is team-scoped (XACA-0862),
  # so a second instance of the same team only re-renders the same file. When a
  # team appears both as a concrete instance and bare, the concrete instance
  # must win: its --project is the renderer's fallback default when the
  # registry yields no unique live match. A stable partition (dash-bearing ids
  # first, bare ids after) puts every concrete instance ahead of the bare
  # source-(d) entries; the per-template guard in the loop then drops the rest.
  work_list="$(printf '%s\n' "$work_list" | awk 'NF && index($0, "-") > 0'; printf '%s\n' "$work_list" | awk 'NF && index($0, "-") == 0')"
  local _rendered_templates=" "

  # Iterate line-by-line (XACA-0845-012). `for instance_id in $work_list` was an
  # UNQUOTED expansion: subject to word splitting AND pathname expansion, so an
  # instance id containing a glob metacharacter would have been silently
  # replaced by matching filenames from the caller cwd (or, with no match,
  # passed through as a literal glob). A here-string keeps the loop body in the
  # CURRENT shell, so `updated`/`failed`/`skipped` still accumulate — a pipe
  # into `while` would run the body in a subshell and lose every count.
  while IFS= read -r instance_id; do
    # `<<<` on an empty work_list still yields one empty line.
    [ -n "$instance_id" ] || continue

    # Validate the recovered instance against the shipped templates using
    # ANCHORED shapes only: "<team>" exactly, or "<team>-<rest>". Longest
    # match wins, so a dash-bearing template id beats a shorter template that
    # shares its first component.
    #
    # XACA-0862-016: `base` (the on-disk connect-script filename) cannot be
    # computed from `instance_id` alone — since XACA-0862 the rendered file
    # is TEAM-scoped ("<best_team>-connect.sh"), not instance-scoped, so for
    # any parameterised instance (e.g. "legal-coparenting") the old
    # `"${instance_id}-connect.sh"` named a file ("legal-coparenting-connect.sh")
    # that is never written. That stale name fed both the skip warnings below
    # (naming a nonexistent file) AND the existence check further down, which
    # therefore NEVER found the real team-scoped file and permanently reported
    # "Creating missing" for every parametric instance, even a pure refresh.
    # The skip messages below (before best_team is known) now name the
    # recovered `instance_id` directly instead of guessing a filename; `base`
    # itself is computed AFTER best_team is resolved, from best_team — the
    # only value that actually determines the rendered filename.
    best_team=""
    best_conf=""
    for conf in "$teams_conf_dir"/*.conf; do
      [ -f "$conf" ] || continue
      team_id="$(basename "$conf" .conf)"
      if [ "$instance_id" = "$team_id" ] || [ "${instance_id#"${team_id}-"}" != "$instance_id" ]; then
        if [ "${#team_id}" -gt "${#best_team}" ]; then
          best_team="$team_id"
          best_conf="$conf"
        fi
      fi
    done

    if [ -z "$best_team" ]; then
      if _xaca0862_020_is_known_scoped_out "$instance_id"; then
        print_info "Skipping — no team template matches instance '${instance_id}' (known scoped-out id, not counted as a warning)"
      else
        print_warning "Skipping — no team template matches instance '${instance_id}'"
        skipped=$((skipped + 1))
      fi
      continue
    fi

    # Team-scoped filename (XACA-0862): the installer renders exactly one
    # "<best_team>-connect.sh" per team, never a per-instance file. Compute it
    # from best_team, not instance_id, so both the remaining skip messages and
    # the existence check below name/check the file that will actually exist.
    base="${best_team}-connect.sh"

    # XACA-1871: once per template (see the partition above the loop).
    case "$_rendered_templates" in
      *" ${best_team} "*)
        continue
        ;;
    esac

    # Split the remainder into client/project according to the template's own
    # parameterisation, mirroring compute_instance_id(). Components never
    # contain a dash, so these splits are unambiguous.
    flags="$(_connect_script_team_flags "$best_conf")"
    has_projects="${flags%%|*}"
    requires_client="${flags##*|}"
    remainder="${instance_id#"$best_team"}"
    remainder="${remainder#-}"

    client=""
    project=""
    if [ "$has_projects" = "true" ]; then
      if [ -z "$remainder" ]; then
        # XACA-1871: a bare parameterised id is a TEAM-scoped render (no
        # --client/--project). install-team.sh --connect-only renders the
        # pair without naming an instance; see source (d) above.
        :
      elif [ "$requires_client" = "true" ]; then
        client="${remainder%%-*}"
        project="${remainder#*-}"
        if [ -z "$client" ] || [ -z "$project" ] || [ "$client" = "$remainder" ] || [ "$project" != "${project#*-}" ]; then
          print_warning "Skipping instance '${instance_id}' — cannot split '${remainder}' into <client>-<project> for template '${best_team}'"
          skipped=$((skipped + 1))
          continue
        fi
      else
        project="$remainder"
        if [ "$project" != "${project#*-}" ]; then
          print_warning "Skipping instance '${instance_id}' — project component '${project}' for template '${best_team}' contains a dash"
          skipped=$((skipped + 1))
          continue
        fi
      fi
    elif [ -n "$remainder" ]; then
      print_warning "Skipping instance '${instance_id}' — template '${best_team}' takes no parameters but instance carries suffix '${remainder}'"
      skipped=$((skipped + 1))
      continue
    fi

    # Re-render EXACTLY the instance that exists on disk — never a guessed one.
    install_args=( "$best_team" )
    if [ -n "$client" ]; then
      install_args+=( --client "$client" )
    fi
    if [ -n "$project" ]; then
      install_args+=( --project "$project" )
    fi
    install_args+=( --connect-only --install-dir "${WORKING_DIR}" )

    # XACA-0845: distinguish create from refresh in the output, so a box
    # recovering a missing cockpit script says so rather than silently
    # reporting a "refresh" of a file that did not exist.
    local _action="Refreshing" _action_done="Refreshed"
    if [ ! -f "${WORKING_DIR}/${base}" ]; then
      _action="Creating missing"
      _action_done="Created missing"
    fi

    if [ "$DRY_RUN" = true ]; then
      _rendered_templates="${_rendered_templates}${best_team} "
      echo "Would render ${instance_id} connect/disconnect scripts (template ${best_team}, $(printf '%s' "$_action" | tr '[:upper:]' '[:lower:]'))"
      updated=$((updated + 1))
      continue
    fi

    print_info "${_action} ${instance_id} connect/disconnect scripts..."
    # `</dev/null` is REQUIRED, not cosmetic (XACA-0845-012). The loop now reads
    # the work list from a here-string on stdin, and a child that reads stdin
    # would swallow the remaining instance ids — install-team.sh can prompt
    # (_ensure_org_config) before its --connect-only early exit, so one
    # unattended upgrade could silently process only the first instance.
    #
    # AITEAMFORGE_CONNECT_REFRESH_SWEEP=true (XACA-0862-024): the DIRECT signal
    # that this --project value was synthesized by this sweep to identify
    # which instance THIS iteration is re-rendering, not a deliberate user
    # choice — replaces the old CONNECT_ONLY proxy install-team.sh's TIER 1
    # used to key off. --connect-only itself stays, unchanged, for its own
    # independent purpose (render scripts only, skip the rest of install).
    if ( AITEAMFORGE_DIR="${WORKING_DIR}" AITEAMFORGE_CONNECT_REFRESH_SWEEP=true bash "$installer" "${install_args[@]}" </dev/null 2>&1 | sed 's/^/    /' ); then
      print_success "${_action_done} ${instance_id} connect/disconnect scripts"
      updated=$((updated + 1))
      # XACA-1871: mark the template only once a render SUCCEEDED, so a failed
      # concrete instance leaves the bare template entry later in the list free
      # to retry the team-scoped render (the pair is team-scoped either way).
      _rendered_templates="${_rendered_templates}${best_team} "
    else
      print_warning "Failed to render ${instance_id} connect/disconnect scripts (continuing)"
      failed=$((failed + 1))
    fi
  done <<< "$work_list"

  if [ $((updated + failed)) -eq 0 ]; then
    print_success "No installed team connect scripts to refresh"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would render ${updated} team connect/disconnect script set(s)"
  elif [ "$failed" -gt 0 ]; then
    print_warning "Rendered ${updated} team connect/disconnect script set(s); ${failed} failed (non-fatal)"
  else
    print_success "Rendered ${updated} team connect/disconnect script set(s)"
  fi
  if [ "$skipped" -gt 0 ]; then
    print_warning "Skipped ${skipped} unrecognised connect-script instance(s) (non-fatal)"
  fi
  return 0
}

# Regenerate per-agent startup scripts (SESSION_DIRECTORY fix, XACA-1215) on
# ALREADY-PROVISIONED teams.
#
# WHY THIS STEP EXISTS: update_mandatory_teams() below skips any team that
# already has a board on disk — that IS its entire non-clobber guarantee
# (XACA-1215-001 §2c) — so it never re-invokes install-team.sh for an
# already-provisioned team, and the SESSION_DIRECTORY generator fix shipped
# in install-team.sh (XACA-1215-003/004) would otherwise never reach a
# machine that was set up BEFORE this fix landed. Left unaddressed, the bug
# (agent panes silently launching in the wrong directory) persists
# indefinitely on every already-installed box (measured live on M4Mini for
# command/dns/spacedock, XACA-1215-001 §3). This step closes that gap by
# delegating to install-team.sh --agent-scripts-only (XACA-1215-005a), which
# resolves TEAM_WORKING_DIR through the EXACT same code path a full install
# uses (conf default, --project/--client + XACA-0485 augmentation, the
# ATF_ENV_TEAM_WORKING_DIR override) and performs no other install side
# effect — no board, registry, team-paths.json, LCARS, zshrc, or persona
# writes.
#
# DISCOVERY mirrors update_connect_scripts' philosophy directly above: never
# glob or guess an instance into existence, act only on concrete evidence
# already on disk. Here that evidence is narrower and simpler than the
# connect-script sweep's three-source union needs to be, because
# generate_per_agent_startup_scripts() (install-team.sh) writes into
# $AITEAMFORGE_DIR/$TEAM_ID/scripts — keyed by the BASE TEMPLATE id, never
# the instance id, even for a parametric team (XACA-1215-001 §2a) — so a
# team is a candidate for THIS step only when its scripts dir already
# contains at least one *-startup.sh carrying our own
# "AITEAMFORGE_GENERATED_VERSION" marker, i.e. a file this generator itself
# previously wrote. A team with ONLY hand-authored scripts (the XACA-0484
# parametric copies the generator has never touched) is left alone here —
# and even if this discovery were ever loosened, the generator's own
# marker guard (XACA-1215-005b) independently refuses to overwrite any
# marker-less file it finds.
#
# RESOLVING TEAM_WORKING_DIR:
#   flat team (TEAM_HAS_PROJECTS=false, at most one instance, keyed by the
#   team id itself): pass the REGISTERED working_dir on record in
#   team-paths.json, when one exists, as a TEAM_WORKING_DIR env override —
#   the exact variable XACA-1215-003 reads via ATF_ENV_TEAM_WORKING_DIR.
#   When no registry entry exists for this team (measured true for BOTH
#   command and dns on M4Mini, XACA-1215-001 §3 — neither appears in
#   `.teams[]` there despite having live, buggy scripts), no override is
#   passed and install-team.sh falls back to the conf's own
#   TEAM_WORKING_DIR — which, after XACA-1215-003, is already the CORRECT
#   value for exactly this case. The registry override is a refinement for
#   a box whose registered path has drifted from the shipped conf, not a
#   requirement for the base fix to reach command/dns.
#
#   parametric team (TEAM_HAS_PROJECTS=true): recover --project/--client
#   the same way update_connect_scripts recovers them — decompose a
#   registered team-paths.json instance key into <team>[-<client>]-<project>
#   using the template's own TEAM_REQUIRES_CLIENT_ID flag, read via the
#   SAME _connect_script_team_flags() helper update_connect_scripts uses.
#   One install-team.sh call per matching registered instance — so a
#   template with two live instances (e.g. two finance projects) gets its
#   shared per-team scripts dir rendered once per instance, last call wins,
#   exactly the same "team-scoped shared render target" behaviour
#   update_connect_scripts already has for its own team-scoped connect
#   script (XACA-1215-001 §2b — a pre-existing property of the shared-
#   scripts-dir design, not something this step introduces or is scoped to
#   fix). A parametric team with NO recoverable registered instance still
#   gets exactly one call with no --project/--client, so install-team.sh's
#   own TEAM_DEFAULT_PROJECT fallback (XACA-0485) resolves it rather than
#   this step silently doing nothing for that team.
update_generated_agent_scripts() {
  print_section "Regenerating Per-Agent Startup Scripts (SESSION_DIRECTORY fix, XACA-1215)"

  local teams_conf_dir="${FRAMEWORK_DIR}/share/teams"
  local installer="${LIBEXEC_DIR}/installers/install-team.sh"

  if [ ! -d "$teams_conf_dir" ]; then
    print_warning "Team configs not found ($teams_conf_dir) — skipping per-agent script regen"
    return 0
  fi
  if [ ! -f "$installer" ]; then
    print_warning "install-team.sh not found ($installer) — skipping per-agent script regen"
    return 0
  fi

  local updated=0 failed=0 skipped=0
  local team_dir team_id conf scripts_dir f flags has_projects requires_client
  local has_marker reg_working_dir instances instance_id remainder client project
  local -a install_args
  local _tp_reg_file="${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}"

  for team_dir in "${WORKING_DIR}"/*/; do
    [ -d "$team_dir" ] || continue
    team_id="$(basename "$team_dir")"
    scripts_dir="${team_dir}scripts"
    [ -d "$scripts_dir" ] || continue

    conf="${teams_conf_dir}/${team_id}.conf"
    [ -f "$conf" ] || continue

    # Candidate ONLY if at least one *-startup.sh in this team's scripts dir
    # already carries our own marker (see discovery note above).
    has_marker=false
    for f in "$scripts_dir/${team_id}-"*-startup.sh; do
      [ -f "$f" ] || continue
      if grep -q "AITEAMFORGE_GENERATED_VERSION" "$f" 2>/dev/null; then
        has_marker=true
        break
      fi
    done
    [ "$has_marker" = true ] || continue

    flags="$(_connect_script_team_flags "$conf")"
    has_projects="${flags%%|*}"
    requires_client="${flags##*|}"

    if [ "$has_projects" != "true" ]; then
      # Flat team — at most one instance, keyed by team_id itself.
      reg_working_dir=""
      if [ -f "$_tp_reg_file" ] && command -v python3 >/dev/null 2>&1; then
        reg_working_dir="$(python3 - "$_tp_reg_file" "$team_id" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    entry = (cfg.get("teams", {}) or {}).get(sys.argv[2]) or {}
    wd = entry.get("working_dir")
    if wd and isinstance(wd, str):
        print(wd)
except Exception:
    pass
PYEOF
)"
      fi

      if [ "$DRY_RUN" = true ]; then
        if [ -n "$reg_working_dir" ]; then
          echo "Would regenerate ${team_id} per-agent startup scripts (TEAM_WORKING_DIR=${reg_working_dir})"
        else
          echo "Would regenerate ${team_id} per-agent startup scripts (conf default working dir)"
        fi
        updated=$((updated + 1))
        continue
      fi

      print_info "Regenerating ${team_id} per-agent startup scripts..."
      if ( AITEAMFORGE_DIR="${WORKING_DIR}" TEAM_WORKING_DIR="${reg_working_dir}" \
           bash "$installer" "$team_id" --install-dir "${WORKING_DIR}" --agent-scripts-only \
           </dev/null 2>&1 | sed 's/^/    /' ); then
        print_success "Regenerated ${team_id} per-agent startup scripts"
        updated=$((updated + 1))
      else
        print_warning "Failed to regenerate ${team_id} per-agent startup scripts (continuing)"
        failed=$((failed + 1))
      fi
      continue
    fi

    # Parametric team — recover client/project the same way
    # update_connect_scripts does: decompose registered team-paths.json
    # instance keys whose prefix matches this team_id.
    instances=""
    if [ -f "$_tp_reg_file" ] && command -v python3 >/dev/null 2>&1; then
      instances="$(python3 - "$_tp_reg_file" "$team_id" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
    team_id = sys.argv[2]
    teams = cfg.get("teams", {}) or {}
    for instance_id in teams.keys():
        instance_id = str(instance_id)
        if instance_id == team_id or instance_id.startswith(team_id + "-"):
            print(instance_id)
except Exception:
    pass
PYEOF
)"
    fi

    if [ -z "$instances" ]; then
      # No registered instance recoverable — one call with no --project/
      # --client, so install-team.sh's own TEAM_DEFAULT_PROJECT fallback
      # (XACA-0485) resolves it rather than silently skipping the team.
      instances="$team_id"
    fi

    while IFS= read -r instance_id; do
      [ -n "$instance_id" ] || continue
      remainder="${instance_id#"$team_id"}"
      remainder="${remainder#-}"
      client=""
      project=""
      if [ -n "$remainder" ]; then
        if [ "$requires_client" = "true" ]; then
          client="${remainder%%-*}"
          project="${remainder#*-}"
          if [ -z "$client" ] || [ -z "$project" ] || [ "$client" = "$remainder" ]; then
            print_warning "Skipping instance '${instance_id}' — cannot split '${remainder}' into <client>-<project> for template '${team_id}'"
            skipped=$((skipped + 1))
            continue
          fi
        else
          project="$remainder"
        fi
      fi

      install_args=( "$team_id" --install-dir "${WORKING_DIR}" --agent-scripts-only )
      [ -n "$client" ] && install_args+=( --client "$client" )
      [ -n "$project" ] && install_args+=( --project "$project" )

      if [ "$DRY_RUN" = true ]; then
        echo "Would regenerate ${instance_id} per-agent startup scripts (template ${team_id})"
        updated=$((updated + 1))
        continue
      fi

      print_info "Regenerating ${instance_id} per-agent startup scripts..."
      if ( AITEAMFORGE_DIR="${WORKING_DIR}" bash "$installer" "${install_args[@]}" </dev/null 2>&1 | sed 's/^/    /' ); then
        print_success "Regenerated ${instance_id} per-agent startup scripts"
        updated=$((updated + 1))
      else
        print_warning "Failed to regenerate ${instance_id} per-agent startup scripts (continuing)"
        failed=$((failed + 1))
      fi
    done <<< "$instances"
  done

  if [ $((updated + failed)) -eq 0 ]; then
    print_success "No installed team per-agent startup scripts to regenerate"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would regenerate ${updated} team's per-agent startup script(s)"
  elif [ "$failed" -gt 0 ]; then
    print_warning "Regenerated ${updated} team's per-agent startup script(s); ${failed} failed (non-fatal)"
  else
    print_success "Regenerated ${updated} team's per-agent startup script(s)"
  fi
  if [ "$skipped" -gt 0 ]; then
    print_warning "Skipped ${skipped} unrecognised instance(s) (non-fatal)"
  fi
  return 0
}

# Update top-level runtime helpers laid into WORKING_DIR/scripts/ (XACA-0608, extended).
#
# BUGFIX XACA-0608 (extended scope): the install path lays a set of top-level
# share/scripts/* helpers into $AITEAMFORGE_DIR/scripts/ — some WITH the
# ~/dev-team -> $AITEAMFORGE_DIR path rewrite (install-team.sh's
# _xaca0483_install_script: lcars-launch-helpers.sh, kb-init-team-guard.sh,
# kb-init-team) and some via plain cp (install-shell.sh / install-kanban.sh:
# agent-panel-display.sh, lcars-tmp-dir.sh, fleet-reporter.sh, iterm2_window_manager.py,
# cr-confluence-poller.py, …). The upgrade command refreshed NONE of them. The
# most damaging consequence: lcars-launch-helpers.sh DEFINES resolve_lcars_port
# (XACA-0590). A machine installed before that helper gained the resolver kept a
# FROZEN copy with no resolve_lcars_port, so every <team>-startup.sh fell through
# to the cksum-derived port and served LCARS on the WRONG port even after a brew
# upgrade. This is the actual root cause the team-script-only fix (this PR's
# first pass) did not reach — the startup scripts were refreshed, but the helper
# they source was not. Same refresh-gap / k501 sibling-drift class as the
# per-team scripts.
#
# Design (mirrors update_aux_scripts / update_team_scripts conventions):
#   • SELF-MAINTAINING sweep over every shipped share/scripts/*.sh, *.py and the
#     extensionless kb-init-team, targeting WORKING_DIR/scripts/<name>. A newly
#     shipped helper is covered with NO edit here — this is the whole point, to
#     stop re-introducing the hardcoded-list drift this bug class keeps causing.
#   • Refresh ONLY targets that ALREADY exist in WORKING_DIR/scripts/ (upgrade
#     never materialises files a given machine's install layout did not lay down;
#     e.g. cr-confluence-poller.py only exists if kanban CR pollers were set up).
#   • Render through the SAME rewrite-aware _xaca0608_render_team_script the
#     install path uses. The sed is a safe no-op for files without the pattern,
#     so a single code path correctly handles both the rewrite-carrying helpers
#     (lcars-launch-helpers.sh: 10 refs, agent-panel-display.sh: 4, …) and the
#     plain ones — without a parallel cp branch to drift out of sync.
#   • EXCLUDE the aux-map's scripts/-destined basenames (kb-cr.sh, auto-upgrade.sh,
#     cellar-watch-trigger.sh, deploy-worktree-personas.sh) — update_aux_scripts
#     owns those. One owner per file (no double-refresh). The exclusion set is
#     DERIVED from _xaca0608_aux_script_map so it can never drift from the map.
# XACA-0673: Mandatory shared modules that other ALREADY-INSTALLED cockpit
# scripts import/source. update_runtime_helpers MUST materialise these on upgrade
# even when the working-dir target is ABSENT — otherwise a machine that upgrades
# ACROSS the release introducing the dependency gets the importer but never the
# module, breaking the cockpit. Originating incident: iterm2_venv_bootstrap.py
# (added by XACA-0652, imported by iterm-browser.py / iterm2_window_manager.py /
# iterm2_tab_title_prefix.py). The absent-target skip below left upgraded M4Mini
# machines with the refreshed `import iterm2_venv_bootstrap` line in
# iterm-browser.py but no module on disk, so `import iterm2` failed and the LCARS
# web tab never created.
#
# Keep this set MINIMAL: only genuine always-required shared deps that (a) ship in
# share/scripts/ and (b) are imported/sourced by another shipped script. The
# XACA-0673 parity test auto-detects sibling Python imports and FAILS if a newly
# shipped imported module is missing from this set — so it cannot silently drift.
# Newline-delimited basenames; exact-line membership test.
# XACA-0698: kb-init-team and its guard are now installed for ALL teams (not just
# parametric ones) via install_kb_init_team_scripts() in install-kanban.sh. Add both
# to the mandatory materialize set so boxes UPGRADED across this release also get them;
# without this, the install-side fix creates an asymmetry where fresh installs work but
# pre-existing upgraded boxes stay broken. The XACA-0673 parity gate only checks Python
# sibling-imports, so adding shell scripts here does not affect that gate.
# XACA-0774: remote-tmux-attach.sh is a BRAND-NEW file referenced (as a LOCAL
# client-side path) by the rendered *-connect.sh scripts. It already carries the
# .sh extension, so update_runtime_helpers' self-maintaining *.sh glob sweep
# refreshes it automatically once present — no _xaca0608_aux_script_map entry
# needed (that map is only for basenames the glob does NOT already cover, e.g.
# the extensionless kb-port-reconcile). But since this is a NEW file, existing
# installs have no target on disk yet, and the sweep's default rule is "only
# refresh what's already there" — so it needs the same materialize-when-absent
# treatment as kb-init-team-guard.sh above, or upgraded machines never get it.
# XACA-0775: lcars-launch-helpers.sh defines has_iterm_gui, which the rendered
# *-connect.sh scripts now CALL (the probe used to be inlined in the template).
# It reaches a machine three ways, and only two of them are covered without this
# entry: aiteamforge-setup.sh copies share/scripts/* unconditionally, so both
# `setup` call sites of `install-team.sh --connect-only` are fine. The THIRD call
# site is update_connect_scripts() in this file (XACA-0814), reached from
# `aiteamforge upgrade` — which does NOT run setup's copy step. Without this
# entry the sweep's default "only refresh what's already there" rule applies, so
# an upgrade can hand a machine a freshly-rendered connect script that depends on
# a helper the same run declined to create. The failure is quiet rather than
# fatal (has_iterm_gui resolves to command-not-found, the `if` takes its else
# branch, and connect completes via the Terminal.app fallback) — it just reports
# "iTerm2 not running" on a machine where iTerm2 is running. Materialising here
# rather than special-casing the connect-only block also covers team-startup.sh,
# which has hard-depended on this same file since XACA-0563.
# XACA-0395: kb-api-key is a BRAND-NEW extensionless file — the exact case the
# XACA-0774 comment above predicted for a future addition. It ships to fresh
# installs via install-shell.sh::install_helper_scripts(), but that function is
# only ever called from aiteamforge-setup.sh, never from this upgrade command
# (verified: install_helper_scripts/install_shell_environment do not appear in
# this file). Without this entry, an existing machine that upgrades across the
# XACA-0395 release gets the new auth-gate code (server.py / auth-middleware.js
# refresh through their own sweeps) but never gets the tool needed to provision
# the key that gate checks — kanban-helpers.sh resolves
# ${AITEAMFORGE_DIR}/scripts/kb-api-key as its PRIMARY path, so the gap is not
# cosmetic: an upgraded, un-provisioned machine simply cannot enable auth via
# any supported path. It also needs the glob-sweep entry above (extensionless,
# same reason kb-init-team needed one) — this entry alone is not sufficient,
# since a mandatory-materialize basename that never reaches the sweep loop is
# never evaluated in the first place.
# XACA-1066: kb-host-ready.sh is a BRAND-NEW file, same gap class as
# remote-tmux-attach.sh above — it already carries the .sh extension, so
# update_runtime_helpers' self-maintaining *.sh glob sweep refreshes it
# automatically ONCE PRESENT, but the sweep's default rule is "only refresh
# what's already there", and a machine upgrading across this release has no
# target on disk yet. Without this entry the script that backs
# com.aiteamforge.host-ready.plist (mandatory as of XACA-1066 — see
# lib/launchagents.sh) would never reach an already-installed box: the plist
# would render and load (that half IS covered, generically, by
# update_launchagents()'s mandatory-set loop), launchd would fire it at the
# next login, and it would exec a script that does not exist — a guaranteed
# failure on every upgraded box, silent except in the plist's own log. A
# fresh install/`aiteamforge setup` does not need this entry: `share/scripts/`
# is bulk-copied (and chmod +x'd) wholesale by aiteamforge-setup.sh's
# "Copying framework files" step, which runs before install_kanban_system;
# this list exists specifically for boxes that skip that step because they
# are upgrading, not installing.
# XACA-1078-004: kb-msg-provision is the SAME gap class as kb-api-key above —
# it ships to fresh installs via install-shell.sh::install_helper_scripts(),
# which (per the XACA-0395 note above) is only ever called from
# aiteamforge-setup.sh, never from this upgrade command. Measured 2026-09-04:
# it is absent from $AITEAMFORGE_DIR/scripts/ on BOTH consumer machines
# (darren-m4-mini, darren-m1pro-mbp) today. Without this entry,
# provision_msg_routing() below (the new unconditional upgrade-side call this
# subitem adds) would find no tool to invoke on either box and could only
# report the gap forever — never close it. It is extensionless like
# kb-init-team and kb-api-key, so it also needs the explicit glob-sweep entry
# below (the `*.sh`/`*.py` globs cannot match an extensionless name).
# XACA-1144-003: iterm2_tab_title_prefix.py — SAME gap class as
# iterm2_venv_bootstrap.py above (it is in fact iterm2_venv_bootstrap.py's own
# bootstrap CONSUMER, and ships to the exact same $AITEAMFORGE_DIR/scripts/
# directory). Newly tap-shipped as of XACA-1144-002 — no consumer box has ever
# had it on disk, so without this entry the *.py glob sweep in
# update_runtime_helpers() below would refresh it forever-never on every
# already-installed box (the sweep only refreshes targets already on disk; a
# fresh install gets it for free via aiteamforge-setup.sh's bulk share/scripts/
# copy, which this list does not gate). It already carries the .py extension,
# so — unlike kb-init-team/kb-api-key/kb-msg-provision — it needs no additional
# glob-sweep entry; being present in THIS list is sufficient.
# XACA-1071: kb-spacedock is a BRAND-NEW EXTENSIONLESS file — the same gap class
# as kb-init-team / kb-api-key / kb-msg-provision above, and it needs the SAME
# PAIR of entries for the same reason. It is Space Dock's host-recovery triage
# entrypoint: it fronts the diagnostics that already exist (aiteamforge doctor,
# kb-recover, lcars-health-check.sh --status, kb-sweep-stubs, the auto-upgrade
# log, and this release's own atf_team_provisioned predicate) and files findings
# as XSDK items on the per-machine spacedock board. A recovery tool that never
# reaches the machines that need recovering is worse than no tool at all, so the
# delivery path matters more here than for most scripts.
# A FRESH INSTALL gets it free: aiteamforge-setup.sh bulk-copies (and chmod +x's)
# share/scripts/ wholesale in its "Copying framework files" step. An UPGRADE onto
# an already-installed box does NOT — update_runtime_helpers()'s default rule is
# "only refresh what's already there", and an absent target is skipped forever.
# Every machine in the fleet today is in the second category, which is precisely
# the XACA-0585 shape (tap installed the lcars-health LaunchAgent but never laid
# down the script it called — exit 127).
# THIS ENTRY ALONE IS NOT SUFFICIENT. Being extensionless, it also needs the
# explicit glob-sweep entry below: the sweep's *.sh / *.py globs cannot match a
# bare name, and a mandatory-materialize basename that never reaches the sweep
# loop is never evaluated in the first place (see the XACA-0395 note above).
# XACA-1160: gh-bot-review.sh / gh-bot-test.sh are BRAND-NEW tap-shipped files
# (this release), and the SAME gap class as kb-host-ready.sh above. The tap has
# shipped the gh-bot-review / gh-bot-test ALIASES for a long time while shipping
# NEITHER script — measured on darren-m1pro-mbp, which has both aliases and
# neither file, so both PR gates are unusable there. install-shell.sh's
# install_helper_scripts() now copies them, but that function is only ever
# reached from aiteamforge-setup.sh, never from this upgrade command (the same
# verification the XACA-0395 note above records), so a fresh install is covered
# and an ALREADY-INSTALLED box is not. Without this entry update_runtime_helpers'
# default "only refresh what's already there" rule applies to a target that has
# never existed on any consumer box, and the aliases repointed at
# $AITEAMFORGE_DIR/scripts/ in cc-aliases.sh would resolve to a file the upgrade
# declined to create — trading one broken path for another.
# Both carry the .sh extension, so — like kb-host-ready.sh and
# iterm2_tab_title_prefix.py, and UNLIKE kb-init-team / kb-api-key /
# kb-msg-provision / kb-spacedock — the *.sh glob sweep below already reaches
# them once present; being in THIS list is sufficient and no extra explicit
# glob-sweep entry is needed.
#
# ── XACA-1184-002/-008: team-account-display.sh ─────────────────
# The shared resolver for a team's routed ai.credential, sourced by
# display-agent-avatar.sh and by the nine team banners. It reaches this list for
# exactly the reason the gh-bot pair above does, and it is a NEW file, so the
# "refresh only what this machine already installed" default would skip it on
# every existing box without fail — no consumer has ever had it. It is also
# worse than a missing executable when absent: the callers guard on
# `command -v atf_team_account_fields`, so a box that never materialises it
# silently renders EMPTY account labels instead of erroring, and the upgrade
# looks clean. Carries .sh, so — as above — this list is sufficient and no
# extra glob-sweep entry is needed.
#
# ── XACA-1225-002: msg-inbox-check.sh ─────────────────
# The kb-msg inbox hook script never shipped to any consumer at all (it was
# missing from install-shell.sh's helper copy loop, not merely from this
# upgrade list — see that loop's own comment). It is a NEW file for every
# already-installed box, so the same "refresh only what already exists"
# default would skip it forever without this entry. Carries .sh, so — as
# above — this list is sufficient and no extra glob-sweep entry is needed.
#
# ── XACA-1239: cr-schema-validator.py ─────────────────
# Backs LCARS GET /api/kanban/cr/evidence-map, which server.py resolves from
# $AITEAMFORGE_DIR/scripts on consumer installs. NEW for every installed box,
# so it must be materialized, not merely refreshed. Carries .py, which the
# sweep's glob already covers, so this list is sufficient.
# XACA-1282-007: kb-compaction-premise-check.sh is the XACA-1277 compaction-threshold
# premise ratchet, newly mirrored into share/scripts/ by sync-tap.sh in this ticket.
# Identical situation to XACA-0774's remote-tmux-attach.sh above: it CARRIES the .sh
# extension, so update_runtime_helpers' self-maintaining *.sh sweep refreshes it once
# present and it needs NO _xaca0608_aux_script_map entry — but it is a BRAND-NEW file,
# so every already-installed box has no target on disk and the sweep's "only refresh
# what's already there" default would skip it forever. The three machines this ratchet
# exists for (M4Mini, M1Pro, M1Mini) are ALL already-installed, so without this entry
# the mirror delivers to fresh installs only — i.e. to none of them. Same install-vs-
# upgrade asymmetry as XACA-0751/0761/0771.
# XACA-1283-002: kb-compaction-quality-watch.sh, the P=50 quality-regression watch
# (docs/compaction-quality-watch.md). Same situation as the premise ratchet directly
# above: a brand-new .sh on every already-installed box, needed on M4Mini/M1Pro/M1Mini
# for baseline capture and post-Stage-2 watching, so it must be materialized here.
# XACA-1300 (B2): kb-token-report, the per-machine weekly token-aggregate tool.
# fleet-reporter.sh's send_token_reports() runs it from $AITEAMFORGE_DIR/scripts on
# tap machines. Brand-new on every already-installed box AND extensionless, so it
# needs BOTH this entry (materialise when absent) and an explicit entry in
# update_runtime_helpers' sweep loop (the *.sh/*.py globs cannot match it) —
# the kb-pr-monitor (XACA-1275) shape. Missing either, upgraded machines never
# receive it and the fleet collects no token aggregates from them.
# XACA-1300-014: the session-account-map recorder chain
# (session-account-map-headless.sh -> session-account-map-record.sh ->
# session-account-map.py). BRAND-NEW on every already-installed box -- measured:
# ~/.claude/.session-account-map.jsonl did not exist on any tap machine because
# none of the three ever shipped -- so the "refresh only what exists" default
# would skip all three forever. cc-aliases.sh guards the helper with `-x`, so an
# absent chain degrades to an UNRECORDED launch, never an error: nothing would
# surface the gap. .sh/.py, so the glob sweep reaches them once listed here; no
# extensionless sweep entry is needed.
# XACA-1312: cc-account-routing.sh (the credential-routing core cc-aliases.sh
# now sources) and vault-fetch.sh (its Tier-1 vault dependency, U1: consumers
# become vault-primary / env-var-failover). BRAND-NEW on every already-
# installed box, same "refresh only what exists" gap as the recorder chain
# above -- without this entry, cc/ccc on an upgraded (not freshly installed)
# consumer would refuse forever (design §6: a missing core is fail-closed,
# not a silent unrouted launch). Both are .sh, so the glob sweep reaches them
# once listed here. vault-fetch.js (their require()'d sibling, no .sh/.py
# extension) is NOT reachable by this sweep at all -- see the dedicated
# materialize step in update_runtime_helpers() below.
# XACA-1313: cc-credential-team-resolver.sh, sourced by cc-account-routing.sh
# (sibling-first) to map a bare "freelance" SESSION_TYPE to the registered
# freelance-<client>-<project> instance whose ai.credential LCARS saves.
# BRAND-NEW on every already-installed box (measured on M4Mini 0.20.21:
# absent). Absent file degrades to looking up bare "freelance" -- no
# error, but every freelance instance route is silently ignored -- so
# nothing would surface the gap. .sh, reached by the glob sweep once listed.
# XACA-1342-019: kb-release-config-validate.sh (thin zsh CLI dispatcher) and
# release_config_validate.py (the library it dispatches to). BRAND-NEW on
# every already-installed box: sync-tap.sh only started mirroring them into
# share/scripts/ in this ticket, so an upgraded (not freshly installed)
# consumer has no target on disk and the "refresh only what exists" default
# would skip both forever, identical to the XACA-1312/1313 gap above. Both
# carry a .sh/.py extension, so the glob sweep reaches them once listed here
# -- no extensionless sweep entry needed. release_config_validate.py's three
# JSON schema siblings (release_config_schemas/*.schema.json) carry neither
# extension the sweep globs for NOR a flat scripts/ destination -- see the
# dedicated materialize step in update_runtime_helpers() below.
# XACA-1454: release_fact_dictionary.py, release_profile_resolver.py,
# release_profile_validate.py, release_template_render.py. Mirrored into
# share/scripts/ by XACA-1349 (tap 63aafdb2) but never listed here, so the
# test-xaca-0673 PARITY guard has been red since. They are imported by shipped
# kanban-hooks (release_cr_stage.py, release_cr_facts.py,
# release_cr_record_publish.py, release_notify.py), which update_kanban_hooks
# rsyncs on every upgrade -- so an upgraded consumer gets the importers and
# none of the modules (measured: release_cr_facts / release_cr_stage raise
# ModuleNotFoundError: release_fact_dictionary). share/scripts/kb-wiki also
# imports two of them. All four are .py, so the glob sweep reaches them once
# listed. (kb-wiki itself was extensionless and not in the sweep, so it was not
# refreshed on upgrade -- that gap is closed by XACA-1460 below.)
# XACA-1460: six more extensionless shipped scripts that no sweep reached:
# aiteamforge-paths, kb-notify, kb-release-push-promote, kb-release-version-bump,
# kb-release-version-gate and kb-wiki. The *.sh/*.py globs cannot match an
# extensionless name, so an upgraded consumer never received them (fresh installs
# were fine: aiteamforge-setup.sh bulk-copies share/scripts/) and a stale copy was
# never refreshed. Each needs BOTH this entry (materialise when absent) and an
# explicit entry in update_runtime_helpers' sweep loop -- the kb-pr-base
# (XACA-1449) / kb-token-report (XACA-1300) shape. kb-tap-release is deliberately
# NOT listed or swept: dev-only, needs an outer dev-team checkout + kb-tap-lock.sh.
# aiteamforge-team-paths-wizard.py (XACA-1460-012): aiteamforge-paths execs it from
# its own dir (WIZARD_PY="${SCRIPT_DIR}/..."), so materialising the wrapper without
# it makes `aiteamforge-paths init` exit 1. It is *.py, so the glob reaches it.
# XACA-1607: kb-where is extensionless too, so it needs the same pair of entries
# (this list + the sweep loop) or an upgraded consumer never receives it.
# XACA-1878: kb-release-orchestrate (the release-orchestrator monitor CLI the tap
# coordinator prompt runs) is extensionless and brand-new on upgraded boxes: same pair.
# XACA-1851: kb-sync-branch (the "Sync Local Release Branch" gate and the release
# close-out's printed LOCAL SYNC step) is extensionless and brand-new too: same pair.
# XACA-1753: the fleet session-guard set. These are SessionStart/Stop hook
# guards (kb-*-guard.sh, kanban-crash-detect.sh, kb-session-knowledge-check.sh,
# kb-where-refresh.sh), the checkers they exec (kb-*-check.sh/.py, resolved
# beside the guard via its own dirname) and aitf-root.sh (the shared root
# resolver every one of them sources). BRAND-NEW on every already-installed
# box: sync-tap.sh only started mirroring them into share/scripts/ in this
# ticket, so the "refresh only what exists" default would skip all of them
# forever on an upgraded (not freshly installed) machine -- same gap class as
# XACA-1342-019. Guards without their checker/aitf-root fail open silently, so
# the whole set must land together. All are .sh/.py, so the glob sweep in
# update_runtime_helpers() reaches them once listed here; none is aux-owned
# (_xaca0608_aux_script_map) and none carries a ~/dev-team placeholder, so
# _xaca0608_render_team_script copies them byte-identically and sets +x.
# A follow-on guard (e.g. XACA-1753-006's kb-live-config-drift-guard.sh /
# kb-live-config-drift-check.sh) is a ONE-LINE addition below.
_xaca0673_mandatory_materialize_basenames() {
  cat <<'EOF'
iterm2_venv_bootstrap.py
iterm2_tab_title_prefix.py
iterm2_claude_active_watch.py
kb-init-team-guard.sh
kb-init-team
kb-run-marker.sh
remote-tmux-attach.sh
lcars-launch-helpers.sh
lcars-remote-atf-resolve.sh
kb-api-key
kb-ttyd-bridge.sh
kb-host-ready.sh
kb-msg-provision
kb-spacedock
kb-pr-monitor
kb-pr-base
gh-bot-review.sh
gh-bot-test.sh
team-account-display.sh
msg-inbox-check.sh
cr-schema-validator.py
kb-compaction-premise-check.sh
kb-compaction-quality-watch.sh
kb-token-report
token_scan.py
session-account-map-headless.sh
session-account-map-record.sh
session-account-map.py
cc-account-routing.sh
vault-fetch.sh
cc-credential-team-resolver.sh
kb-release-config-validate.sh
release_config_validate.py
release_fact_dictionary.py
release_profile_resolver.py
release_profile_validate.py
release_template_render.py
aiteamforge-paths
kb-notify
kb-release-push-promote
kb-release-version-bump
kb-release-version-gate
kb-wiki
kb-where
kb-release-orchestrate
kb-sync-branch
aiteamforge-team-paths-wizard.py
aitf-root.sh
kb-gh-credential-guard.sh
kb-knowledge-sync-guard.sh
kanban-crash-detect.sh
kb-session-knowledge-check.sh
kb-team-registry-loss-guard.sh
kb-lcars-port-drift-guard.sh
kb-where-refresh.sh
kb-gh-credential-check.sh
kb-team-registry-loss-check.py
kb-knowledge-sync-health-check.sh
kb-lcars-port-drift-check.sh
kb-live-config-drift-guard.sh
kb-live-config-drift-check.sh
kb-agent-wait-state.sh
kb-theme
theme_packs.py
EOF
}

# XACA-1753-005: shipped scripts that must be installed VERBATIM, never through
# _xaca0608_render_team_script. The render rewrites every `~/dev-team`,
# `$HOME/dev-team` and /Users/<u>/dev-team literal to this machine's WORKING_DIR.
# aitf-root.sh, kb-knowledge-sync-health-check.sh and kb-live-config-drift-check.sh
# carry such literals ON PURPOSE (aitf-root.sh: "the ONLY place a hardcoded
# dev-team path is allowed to live" -- the legacy-checkout fallback), and a fresh
# install copies them byte-for-byte (install-shell.sh cp), so rendering on
# upgrade made upgrade and install DISAGREE about the file's content (measured:
# 3 of the 14 session-guard files differed from source after a render).
# Newline-delimited exact basenames; add a name here, not a sed exception.
_xaca1753_verbatim_basenames() {
  cat <<'EOF'
aitf-root.sh
kb-knowledge-sync-health-check.sh
kb-live-config-drift-check.sh
EOF
}

update_runtime_helpers() {
  print_section "Updating Runtime Helper Scripts"

  local scripts_source="${FRAMEWORK_DIR}/share/scripts"
  local scripts_dest="${WORKING_DIR}/scripts"

  if [ ! -d "$scripts_source" ]; then
    print_warning "Framework share/scripts not found"
    return
  fi
  if [ ! -d "$scripts_dest" ]; then
    print_warning "No working-dir scripts/ directory (nothing to refresh)"
    return
  fi

  # Basenames owned by update_aux_scripts (avoid double-refresh). Loaded into a
  # newline-delimited string for a simple membership test below.
  local aux_owned
  aux_owned="$(_xaca0608_aux_scriptdir_basenames)"

  local updated=0
  local src name target
  # Sweep shipped helpers. kb-init-team, kb-api-key, kb-msg-provision,
  # kb-spacedock (XACA-1071), kb-pr-monitor (XACA-1275), kb-pr-base (XACA-1449), kb-token-report
  # (XACA-1300) and aiteamforge-paths, kb-notify, kb-release-push-promote,
  # kb-release-version-bump, kb-release-version-gate, kb-wiki (XACA-1460) are
  # extensionless, so each is listed explicitly alongside the *.sh / *.py
  # globs (XACA-0395: same gap class as kb-init-team — the glob cannot match
  # an extensionless name; kb-msg-provision added under XACA-1078-004).
  # kb-tap-release is deliberately NOT swept (dev-only: needs an outer dev-team
  # checkout + kb-tap-lock.sh); the XACA-0673 guard allowlists it.
  for src in "$scripts_source"/*.sh "$scripts_source"/*.py "$scripts_source"/kb-init-team "$scripts_source"/kb-api-key "$scripts_source"/kb-msg-provision "$scripts_source"/kb-spacedock "$scripts_source"/kb-pr-monitor "$scripts_source"/kb-pr-base "$scripts_source"/kb-token-report "$scripts_source"/aiteamforge-paths "$scripts_source"/kb-notify "$scripts_source"/kb-release-push-promote "$scripts_source"/kb-release-version-bump "$scripts_source"/kb-release-version-gate "$scripts_source"/kb-wiki "$scripts_source"/kb-where "$scripts_source"/kb-release-orchestrate "$scripts_source"/kb-sync-branch "$scripts_source"/kb-theme; do
    [ -f "$src" ] || continue
    name="$(basename "$src")"
    target="${scripts_dest}/${name}"

    # Owned by update_aux_scripts? Skip (exact-line match against the derived set).
    case $'\n'"${aux_owned}"$'\n' in
      *$'\n'"${name}"$'\n'*) continue ;;
    esac

    # Refresh only what this machine already installed under scripts/ — EXCEPT
    # mandatory shared modules, which must be materialised even when absent
    # (XACA-0673; see _xaca0673_mandatory_materialize_basenames above).
    if [ ! -f "$target" ]; then
      case $'\n'"$(_xaca0673_mandatory_materialize_basenames)"$'\n' in
        *$'\n'"${name}"$'\n'*) : ;;   # mandatory shared module — materialise it
        *) continue ;;                 # optional/layout-specific — skip if absent
      esac
    fi

    print_info "Updating scripts/${name}..."
    if [ "$DRY_RUN" = false ]; then
      # Rewrite-aware render (sets exec bit). No-op rewrite for plain files.
      # XACA-1753-005: verbatim set is copied byte-for-byte (atomic, +x) instead.
      case $'\n'"$(_xaca1753_verbatim_basenames)"$'\n' in
        *$'\n'"${name}"$'\n'*) _aitf_atomic_write_script "$target" cat "$src" ;;
        *) _xaca0608_render_team_script "$src" "$target" ;;
      esac
      print_success "Updated scripts/${name}"
    else
      echo "Would update: scripts/${name}"
    fi
    updated=$((updated + 1))
  done

  # XACA-1322-002: mirror the FULL shared _aitf_consumer_datafiles() list
  # (msg-client.js, vault-keygen.js, vault-fetch.js, package.json,
  # package-lock.json — lib/msg-client-deps.sh, sourced near the top of this
  # file) instead of the single vault-fetch.js special case XACA-1312 added
  # here. History: none of these five carry a .sh/.py extension, so the
  # executable sweep loop above can never reach any of them (same reason
  # XACA-1312 needed its own materialize step for vault-fetch.js alone). The
  # narrower XACA-1312 scope was itself the bug XACA-1322 was filed over: an
  # upgrade could land a FRESH vault-fetch.js next to a STALE vault-keygen.js
  # (vault-fetch.js calling kg.resolveFleetUrl, which the old sibling doesn't
  # define yet), and msg-client.js/package.json/package-lock.json were never
  # refreshed on upgrade at all — consumers hit
  # `vault-fetch.js:521 TypeError: kg.resolveFleetUrl is not a function`.
  # Reading the shared list (rather than re-hardcoding a longer one here)
  # means this loop and install-shell.sh's install_helper_scripts() datafile
  # loop can never drift apart on WHICH datafiles ship — the same
  # single-source-of-truth discipline XACA-1322-001 already applied to the
  # list itself. Always overwritten (never gated on "already exists" the way
  # the executable sweep's absent-target check is) — a present-but-STALE
  # sibling is exactly this bug, so skipping an existing dest would leave the
  # crash in place; a missing dest must also be created, same as the prior
  # vault-fetch.js-only step always did.
  #
  # KNOWN GAP (XACA-0912, not fixed here — separate ticket, user decision):
  # this whole function returns early above if WORKING_DIR/scripts/ is
  # absent, so on a box that hits that early return this loop (like every
  # other refresh in this function) never runs either.
  local _datafile _df_src _df_dest
  for _datafile in $(_aitf_consumer_datafiles); do
    _df_src="${scripts_source}/${_datafile}"
    _df_dest="${scripts_dest}/${_datafile}"
    if [ -f "$_df_src" ]; then
      print_info "Updating scripts/${_datafile}..."
      if [ "$DRY_RUN" = false ]; then
        cp "$_df_src" "$_df_dest"
        chmod 644 "$_df_dest"
        print_success "Updated scripts/${_datafile}"
      else
        echo "Would update: scripts/${_datafile}"
      fi
      updated=$((updated + 1))
    fi
  done

  # XACA-1342-019: release-config validator JSON schemas
  # (release_config_schemas/*.schema.json). release_config_validate.py
  # resolves these from a release_config_schemas/ sibling directory next to
  # itself (see the sync_file comment on the release_config_validate.py
  # mirror in sync-tap.sh) — without them the CLI is present but every
  # validation call fails on a missing schema file. Neither the *.sh/*.py
  # glob sweep above nor the flat-file datafile loop just above can reach
  # these: they carry a .json extension AND live in a subdirectory of
  # scripts/, not scripts/ itself. Always (re)written, same discipline as the
  # datafile loop directly above — a present-but-STALE schema is the same bug
  # as a missing one, so gating on "already exists" would leave a stale
  # schema in place forever. mkdir -p covers both the brand-new-subdirectory
  # case (upgraded box that never had release_config_schemas/) and the
  # already-materialized case (no-op).
  local _schemas_src_dir="${scripts_source}/release_config_schemas"
  if [ -d "$_schemas_src_dir" ]; then
    local _schema_src _schema_dest _schema_name
    for _schema_src in "$_schemas_src_dir"/*.schema.json; do
      [ -f "$_schema_src" ] || continue
      _schema_name="$(basename "$_schema_src")"
      _schema_dest="${scripts_dest}/release_config_schemas/${_schema_name}"
      print_info "Updating scripts/release_config_schemas/${_schema_name}..."
      if [ "$DRY_RUN" = false ]; then
        mkdir -p "${scripts_dest}/release_config_schemas"
        cp "$_schema_src" "$_schema_dest"
        chmod 644 "$_schema_dest"
        print_success "Updated scripts/release_config_schemas/${_schema_name}"
      else
        echo "Would update: scripts/release_config_schemas/${_schema_name}"
      fi
      updated=$((updated + 1))
    done
  fi

  # XACA-1443-001: dormant CI-runner provisioning bundle (scripts/ci-runner/). A
  # subdirectory, so neither the flat *.sh/*.py sweep nor the datafile loop above
  # reaches it -- without this step upgraded boxes would never receive it (the
  # XACA-1449 install-vs-upgrade asymmetry). Always (re)written, materialised when
  # absent. Files only: this NEVER runs provision-host.sh, creates a user, loads a
  # plist or registers a runner; `aiteamforge ci enable` is the only activation.
  _aitf_install_ci_runner_bundle "$scripts_source" "$scripts_dest" "$([ "$DRY_RUN" = true ] && echo dry)"
  updated=$((updated + AITF_CI_BUNDLE_COUNT))

  # XACA-1394-005: power-guard bundle (scripts/power-guard/). A subdirectory, like the CI
  # bundle above, so only this step reaches it; always (re)written, materialised when absent.
  _aitf_install_power_guard_bundle "$scripts_source" "$scripts_dest" "$([ "$DRY_RUN" = true ] && echo dry)"
  updated=$((updated + AITF_PG_BUNDLE_COUNT))

  # XACA-1402-011: iMessage relay bundle (scripts/imessage-relay/). A subdirectory, so only
  # this step reaches it; always (re)written, materialised when absent. Files only.
  _aitf_install_imessage_relay_bundle "$scripts_source" "$scripts_dest" "$([ "$DRY_RUN" = true ] && echo dry)"
  updated=$((updated + AITF_IR_BUNDLE_COUNT))

  if [ $updated -eq 0 ]; then
    print_success "All runtime helper scripts up to date"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would update ${updated} runtime helper script(s)"
  else
    print_success "Updated ${updated} runtime helper script(s)"
  fi

  # XACA-1443-013/-015: an ENABLED CI host keeps root-owned copies (/usr/local/libexec), guest scripts in
  # the VM and plists that THIS upgrade just made stale. Print one notice naming `aiteamforge ci refresh`.
  # Read-only and advisory: it never runs sudo, never touches the host, never fails or blocks the
  # upgrade (subshell + `|| true`), and says nothing on a dormant machine (no state file / not enabled).
  if [ "$DRY_RUN" != true ]; then
    (
      _aitf_pv_lib="${scripts_dest}/ci-runner/lib/ci-provision-version.sh"
      [ -r "$_aitf_pv_lib" ] || exit 0
      # shellcheck source=/dev/null
      . "$_aitf_pv_lib" || exit 0
      ci_provision_upgrade_notice "${WORKING_DIR}" "${scripts_dest}/ci-runner"
    ) 2>/dev/null || true
  fi

  # XACA-1394-005: an INSTALLED power-guard daemon executes a ROOT-OWNED payload copy that this
  # (non-root) upgrade cannot refresh. Print the exact sudo re-run when it is stale. Advisory:
  # never runs sudo, never blocks the upgrade, silent when the daemon is not installed.
  if [ "$DRY_RUN" != true ]; then
    _aitf_power_guard_upgrade_notice "${scripts_dest}" || true
  fi

  # XACA-1402-011: an INSTALLED iMessage relay runs a copy at scripts/imessage-relay.js that this
  # upgrade does not refresh. Print the exact re-run when it differs from the staged client/.
  # Advisory: never runs the installer or launchctl, silent when the agent is not installed.
  if [ "$DRY_RUN" != true ]; then
    _aitf_imessage_relay_upgrade_notice "${scripts_dest}" || true
  fi

  # XACA-0677: Refresh the root-level iterm2_window_manager.py copy.
  # open_lcars_tab (lcars-launch-helpers.sh) invokes ${WORKING_DIR}/iterm2_window_manager.py
  # directly — NOT the scripts/ copy. install_iterm2_window_manager() lays this down via plain
  # cp (no path rewrite; the file self-locates at runtime via os.path.dirname(__file__)).
  # update_runtime_helpers' scripts/ sweep above never touches the root copy, leaving upgraded
  # boxes running a stale iterm2_window_manager.py (e.g. missing the XACA-0652 bootstrap).
  # Convention (XACA-0673 pattern): refresh ONLY if the root copy already exists on disk.
  # Boxes that never installed it keep it absent; a fresh install lays it down correctly.
  local root_wm_src="${FRAMEWORK_DIR}/share/scripts/iterm2_window_manager.py"
  local root_wm_dest="${WORKING_DIR}/iterm2_window_manager.py"
  if [ -f "$root_wm_dest" ] && [ -f "$root_wm_src" ]; then
    print_info "Updating iterm2_window_manager.py (root copy)..."
    if [ "$DRY_RUN" = false ]; then
      _aitf_atomic_write_script "$root_wm_dest" cat "$root_wm_src"
      print_success "Updated iterm2_window_manager.py (root copy)"
    else
      echo "Would update: iterm2_window_manager.py (root copy)"
    fi
  fi

  # XACA-0610: Refresh the OPERATIVE fleet-monitor/client/fleet-reporter.sh copy.
  # fleet-reporter.sh ships to TWO destinations at install time: a decorative
  # helper copy at ${WORKING_DIR}/scripts/fleet-reporter.sh (via install-shell.sh,
  # covered by the scripts/ sweep above) and the OPERATIVE copy at
  # ${WORKING_DIR}/fleet-monitor/client/fleet-reporter.sh (via
  # install-fleet-monitor.sh) — it is this second, separate-destination copy that
  # the com.aiteamforge.fleet-reporter launchd job actually executes. Because the
  # scripts/ sweep above only walks ${WORKING_DIR}/scripts/, it never reaches
  # fleet-monitor/client/, leaving upgraded boxes running a permanently frozen
  # reporter. Same defect class as XACA-0677's root-level iterm2_window_manager.py.
  # Convention (XACA-0673 pattern): refresh ONLY if the operative copy already
  # exists on disk — machines that opted out of fleet monitoring (XACA-0673)
  # never had it laid down and must not have it materialised here.
  local fr_src="${FRAMEWORK_DIR}/share/scripts/fleet-reporter.sh"
  local fr_dest="${WORKING_DIR}/fleet-monitor/client/fleet-reporter.sh"
  if [ -f "$fr_dest" ] && [ -f "$fr_src" ]; then
    print_info "Updating fleet-monitor/client/fleet-reporter.sh (operative copy)..."
    if [ "$DRY_RUN" = false ]; then
      _aitf_atomic_write_script "$fr_dest" cat "$fr_src"
      print_success "Updated fleet-monitor/client/fleet-reporter.sh (operative copy)"
    else
      echo "Would update: fleet-monitor/client/fleet-reporter.sh (operative copy)"
    fi
  fi
}

# XACA-1225-001: install/refresh the kb-msg Tier-2 sealed-relay client's Node
# dependency (libsodium-wrappers) on an already-provisioned machine. See
# libexec/lib/msg-client-deps.sh for the shared implementation (identical code
# runs on a fresh install via install-shell.sh's install_shell_environment())
# and the full root-cause writeup: kb-msg-provision drives `node
# vault-keygen.js` directly, bypassing msg-client.sh's own lazy-bootstrap, and
# no installer ever ran `npm ci` in scripts/ for a fleet=skip consumer.
#
# Placed AFTER update_runtime_helpers, which is what materialises/refreshes
# scripts/*.sh helpers — including kb-msg-provision itself — on an
# already-installed box (same ordering rationale as provision_msg_routing
# immediately below), and BEFORE provision_msg_routing, which is the exact
# call that fails today with "Cannot find module 'libsodium-wrappers'" when
# this step has never run.
#
# Fail-soft: provision_msg_client_node_deps() always returns 0 (see its own
# header for why) — this wrapper never aborts the upgrade either.
update_msg_client_deps() {
  print_section "kb-msg Client Node Dependencies"

  local scripts_dir="${WORKING_DIR}/scripts"
  if [ ! -d "$scripts_dir" ]; then
    print_warning "No working-dir scripts/ directory — skipping kb-msg client dependency install."
    return 0
  fi

  provision_msg_client_node_deps "$scripts_dir" "$DRY_RUN"
  print_success "kb-msg client Node dependencies checked"
}

# XACA-1078-004: Provision the cross-machine kb-msg routing map
# (~/.aiteamforge/team-machines.json) on EVERY upgrade, not just a fresh
# install. install-kanban.sh's own site (XACA-1078-004's install-side
# counterpart, called only from `aiteamforge setup`) never reaches a box that
# only ever runs `brew upgrade` — the exact install-only-reaches-fresh-installs
# bug class this repo has hit before (XACA-0747/0751/0814). Both consumer
# machines measured 2026-09-04 have NEVER had team-machines.json written (the
# map, its .pre-kb-msg-provision.bak, AND fleet-config.json are all absent) —
# this is the site that closes that gap for them. See
# kanban/plans/XACA-1078/XACA-1078_msg_routing_provisioning.md, "The
# Unattended-Write Contract".
#
# Runs UNCONDITIONALLY: it is not gated on "already installed" or a version
# check — a version-gated backfill would never fire on a box that has been on
# a qualifying version since before this gate existed, which is precisely the
# state both measured consumer machines are in.
#
# Placed AFTER update_runtime_helpers, which is what materialises
# kb-msg-provision itself onto an already-installed box that never had it
# (the _xaca0673_mandatory_materialize_basenames entry added alongside this
# function) — calling this before it would find nothing to invoke on exactly
# the machines that need it, same rationale as the ttyd-bridge reconcile
# function immediately below.
#
# Runs the FULL --unattended run (no --add-team): this call site is
# authorised to speak for the WHOLE machine (Decision 1's scope table — "Tap
# install / aiteamforge upgrade -> the machine's own residency -> whole
# machine"), unlike kb-init-team's narrow single-team assertion. No --server
# is passed: rule 9 permits it only from a value already recorded in
# configuration or supplied by the installer's own operator input, and
# neither is available at this call site — passing a guessed/hard-coded
# default is exactly what rule 9 forbids.
#
# This script runs under `set -eo pipefail` (see top of file). Uses the same
# `if VAR="$(cmd)"; then ... else ... fi` idiom as kb-init-team's own
# XACA-1078-003 site rather than a bare failing assignment or `cmd && other`,
# because either would abort the ENTIRE upgrade right here
# (feedback_set_e_last_line_short_circuit.md). Exit 1 (declined) and exit 2
# (environment problem) are treated IDENTICALLY — warn, continue, never
# propagate, never suppress the reason (Decision 3 / rule 12).
provision_msg_routing() {
  print_section "Machine Routing Map"

  local routing_script="${WORKING_DIR}/scripts/kb-msg-provision"

  if [ "$DRY_RUN" = true ]; then
    echo "Would run: kb-msg-provision --unattended (machine routing map)"
    return 0
  fi

  if [ ! -f "$routing_script" ]; then
    print_warning "ROUTING: NOT PROVISIONED (kb-msg-provision not found at ${routing_script})"
    print_warning "  Run by hand once available: kb-msg-provision --unattended"
    return 0
  fi

  local routing_out routing_rc
  # --quiet suppresses the tool's routine stdout report; its decline/
  # environment messages always print to stderr regardless of --quiet
  # (kb-msg-provision's `_notice`/`_die_env`), so `2>&1` here captures
  # exactly the reason, nothing more, for verbatim disclosure below.
  if routing_out="$(python3 "$routing_script" --unattended --quiet 2>&1)"; then
    routing_rc=0
  else
    routing_rc=$?
  fi

  if [ "$routing_rc" -eq 0 ]; then
    print_success "Machine routing map (kb-msg-provision --unattended)"
  else
    print_warning "ROUTING: NOT PROVISIONED (kb-msg-provision exited ${routing_rc})"
    if [ -n "$routing_out" ]; then
      echo "$routing_out" >&2
    fi
    print_warning "  Run by hand to resolve: kb-msg-provision --unattended"
  fi
  return 0
}

# XACA-1225-002: ensure the fleet-reporter LaunchAgent (kb-msg Tier-2 relay
# pull) is installed on an already-provisioned machine, regardless of
# FLEET_MODE / whether the user opted into the full Fleet Monitor dashboard.
# See ensure_msg_relay_reporter() in install-fleet-monitor.sh for the shared
# implementation (the SAME function bin/aiteamforge-setup.sh's own
# unconditional "Install kb-msg Relay Reporter" step calls on a fresh
# install) and fleet-monitor/client/fleet-reporter.sh's own
# _fleet_status_configured() (also XACA-1225-002) for why this deliberately
# never provisions fleet-config.json.
#
# Placed after provision_msg_routing, grouping the three kb-msg upgrade steps
# together in dependency order: client Node deps (update_msg_client_deps) ->
# machine routing map (provision_msg_routing) -> relay-pull LaunchAgent
# (here). None is a hard prerequisite of the others — every step in this
# trio is independently fail-soft and safe to run in any order — but this
# order means a box upgrading for the first time has everything it needs
# ready before the reporter's first cycle fires.
#
# DELIBERATE DIVERGENCE from the XACA-0673/XACA-0610 "never materialise an
# absent file, that could mean the user opted out" convention that governs
# update_runtime_helpers' OWN fleet-reporter.sh refresh (the operative
# fleet-monitor/client/ copy, refreshed only if already present — see that
# block's own comment a short distance above). This function intentionally
# DOES materialise when absent, because absence here has never meant "the
# user opted out": fleet=skip is the tap's own non-interactive default, and
# install_fleet_monitor() never reaches install_fleet_reporter() on that
# path at all — there was never a choice to opt out of. Once this step has
# run once, the operative-copy refresh above takes over for keeping it
# current on every subsequent upgrade.
# XACA-1225-015: idempotent, fail-soft, --dry-run-aware migration for a
# fleet-reporter LaunchAgent plist that predates the Label/interpreter fix
# (XACA-1225-014). update_msg_relay_reporter() below intentionally never
# re-renders an existing plist (see its header) — install-side
# install_fleet_reporter_launchagent() is the only thing that re-renders, and
# it is skipped whenever the plist already exists. Without this, an
# already-provisioned box upgrading through this ticket keeps the wrong
# Label/interpreter forever, and every Label-keyed check (start/status/
# doctor, _xaca0734_launchctl_is_loaded) reads it as "not loaded".
#
# Deliberately narrower than a full re-render: it touches only the two
# fields the XACA-1225-014 fix changed (Label, and ProgramArguments[0] ONLY
# when it is still the old hardcoded /opt/homebrew/bin/bash AND that binary
# is actually missing), and leaves every other key untouched — including a
# hand-edited EnvironmentVariables block (M4Mini/M1Pro both carry a
# hand-added FLEET_MONITOR_API in theirs; a re-render would silently drop
# it).
_xaca1225_migrate_fleet_reporter_label() {
  local plist="$1"
  [ -f "$plist" ] || return 0

  local current_label
  current_label="$(plutil -extract Label raw -o - "$plist" 2>/dev/null || true)"
  local needs_label_fix="false"
  [ "$current_label" = "com.devteam.fleet-reporter" ] && needs_label_fix="true"

  # _XACA1225_LEGACY_BASH_PATH lets a test pin this check to a sandboxed,
  # deterministically-missing path instead of the real
  # /opt/homebrew/bin/bash (which DOES exist on any dev/CI box with Homebrew
  # bash installed, making the "missing -> replace" branch otherwise
  # impossible to exercise without touching real system paths). Unset in
  # production, so the default is unchanged.
  local legacy_interp="${_XACA1225_LEGACY_BASH_PATH:-/opt/homebrew/bin/bash}"
  local current_arg0
  current_arg0="$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)"
  local needs_interp_fix="false"
  if [ "$current_arg0" = "$legacy_interp" ] && [ ! -x "$legacy_interp" ]; then
    needs_interp_fix="true"
  fi

  # Idempotent no-op: already migrated (or nothing to migrate).
  if [ "$needs_label_fix" != "true" ] && [ "$needs_interp_fix" != "true" ]; then
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    print_info "Would migrate fleet-reporter LaunchAgent plist (Label/interpreter): $plist"
    return 0
  fi

  # Unload BEFORE editing, using the file's CURRENT (pre-migration) content —
  # same ordering fix as install_fleet_reporter_launchagent's own
  # XACA-1225-015 change: unloading AFTER the edit resolves the job by the
  # NEW Label and orphans the OLD (com.devteam) job until logout.
  _aitf_launchctl unload "$plist" 2>/dev/null || true

  if [ "$needs_label_fix" = "true" ]; then
    plutil -replace Label -string "com.aiteamforge.fleet-reporter" "$plist" 2>/dev/null || true
  fi
  if [ "$needs_interp_fix" = "true" ]; then
    plutil -replace ProgramArguments.0 -string "/bin/bash" "$plist" 2>/dev/null || true
  fi

  _aitf_launchctl load "$plist" 2>/dev/null || true

  # Verify, don't assume (review round 3): `plutil -replace` fails on an
  # unwritable plist, and the `|| true` above would otherwise print success
  # while the old Label stays, repeated on every upgrade. Re-read both keys.
  local after_label after_arg0
  after_label="$(plutil -extract Label raw -o - "$plist" 2>/dev/null || true)"
  after_arg0="$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)"
  if { [ "$needs_label_fix" = "true" ] && [ "$after_label" != "com.aiteamforge.fleet-reporter" ]; } \
     || { [ "$needs_interp_fix" = "true" ] && [ "$after_arg0" != "/bin/bash" ]; }; then
    print_warning "Could not migrate fleet-reporter LaunchAgent plist (Label='${after_label:-?}', interpreter='${after_arg0:-?}'): $plist"
    if [ "$needs_label_fix" = "true" ] && [ "$after_label" != "com.aiteamforge.fleet-reporter" ]; then
      print_info "  Fix by hand: plutil -replace Label -string com.aiteamforge.fleet-reporter \"$plist\", then unload and load it"
    fi
    if [ "$needs_interp_fix" = "true" ] && [ "$after_arg0" != "/bin/bash" ]; then
      print_info "  Fix by hand: plutil -replace ProgramArguments.0 -string /bin/bash \"$plist\", then unload and load it"
    fi
    return 0
  fi
  if [ "${AITEAMFORGE_SKIP_LAUNCHCTL:-}" != "1" ] && type _xaca0734_launchctl_is_loaded >/dev/null 2>&1 \
     && ! _xaca0734_launchctl_is_loaded "com.aiteamforge.fleet-reporter"; then
    print_warning "Migrated fleet-reporter LaunchAgent plist, but com.aiteamforge.fleet-reporter is not registered with launchd: $plist"
    return 0
  fi
  print_success "Migrated fleet-reporter LaunchAgent plist (Label/interpreter): $plist"
  return 0
}

update_msg_relay_reporter() {
  print_section "kb-msg Relay Reporter LaunchAgent"

  local plist_dest="$HOME/Library/LaunchAgents/com.aiteamforge.fleet-reporter.plist"

  # Migrate an old-label/old-interpreter plist BEFORE the "already installed"
  # early return below — that return has never re-rendered an existing
  # plist (see this function's own header comment), so without this step an
  # upgraded box keeps the mismatched Label forever.
  if [ -f "$plist_dest" ]; then
    _xaca1225_migrate_fleet_reporter_label "$plist_dest"
  fi

  if [ -f "$plist_dest" ]; then
    print_success "fleet-reporter LaunchAgent already installed"
    return 0
  fi

  local installer="${LIBEXEC_DIR}/installers/install-fleet-monitor.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-fleet-monitor.sh not found ($installer) — skipping kb-msg relay reporter install"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    print_info "Would install: com.aiteamforge.fleet-reporter LaunchAgent (kb-msg relay pull only; status reporting not configured)"
    return 0
  fi

  print_info "Installing kb-msg relay reporter LaunchAgent (fleet-reporter.sh; status reporting not configured)..."

  # Subshell isolates install-fleet-monitor.sh's `set -u`; the `||` branch
  # keeps the upgrade fail-soft even if sourcing or installing errors.
  # Mirrors update_knowledge_repo's own installer-reuse pattern above.
  # AITEAMFORGE_DIR must be exported: install-fleet-monitor.sh's functions
  # (install_fleet_reporter, install_fleet_reporter_launchagent) read it
  # directly and are never passed it as an argument.
  if (
      AITEAMFORGE_DIR="${WORKING_DIR}"
      export AITEAMFORGE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      ensure_msg_relay_reporter
    ); then
    print_success "kb-msg relay reporter LaunchAgent installed"
  else
    print_warning "kb-msg relay reporter install skipped (non-fatal; upgrade continues)"
  fi
  return 0
}

# XACA-1162: Seed the per-host readiness config (~/.aiteamforge/host-ready.json)
# on EVERY upgrade, not just a fresh install. XACA-1066 shipped
# scripts/kb-host-ready.sh and com.aiteamforge.host-ready.plist through this
# script's own mandatory sets (_xaca0673_mandatory_materialize_basenames /
# _xaca0734_mandatory_launchagent_basenames in libexec/lib/launchagents.sh) —
# both of which correctly reach an already-installed box — but nothing ever
# wrote the CONFIG those two materialize around. Verified over SSH on both
# consumer machines: the plist is installed and loaded, the script is on
# disk, and ~/.aiteamforge/host-ready.json has never existed. The feature
# shipped and does nothing anywhere, because "no config" and "no LaunchAgent"
# both look identical from inside kb-host-ready.sh's own login-time no-op —
# see kanban/plans/XACA-1162/XACA-1162-004-*.md for the full investigation.
#
# Modeled directly on provision_msg_routing() immediately above — same
# shape, same reasoning, same placement constraint:
#
# Runs UNCONDITIONALLY: not gated on "already installed" or a version check.
# A version-gated backfill would never fire on a box that has been on a
# qualifying version since before this gate existed, which is exactly the
# state both measured consumer machines are in.
#
# Placed AFTER update_runtime_helpers, which is what materializes
# scripts/kb-host-ready.sh itself onto an already-installed box that never
# had it — calling this before it would find nothing to invoke on exactly
# the machines that need it. (com.aiteamforge.host-ready.plist's own
# materialization, via update_launchagents' mandatory-launchagent-basenames
# loop, runs much later in this file's run sequence; that is fine here
# because both measured consumer machines already HAVE the plist installed
# and loaded — this ordering constraint is about the SCRIPT, which
# init-config's own opt-out/applicability checks do not depend on the
# plist's presence to evaluate correctly.)
#
# One implementation, two call sites: `kb-host-ready.sh init-config` is the
# SAME subcommand install-kanban.sh's install_host_ready_launchagent() calls
# on a fresh install, so fresh-install and upgrade cannot drift
# (feedback_install_time_provisioning_unreachable_from_upgrade.md). The
# subcommand itself is write-if-absent and fail-soft by contract (never
# aborts, always exits 0) — see its definition in scripts/kb-host-ready.sh
# for the exact seed shape and the opt-out / applicability checks it
# performs.
#
# This script runs under `set -eo pipefail` (see top of file). Uses the same
# `if VAR="$(cmd)"; then ... else ... fi` idiom as provision_msg_routing
# rather than a bare failing assignment or `cmd && other`, because either
# would abort the ENTIRE upgrade right here
# (feedback_set_e_last_line_short_circuit.md).
provision_host_ready_config() {
  print_section "Host-Ready Config"

  local hr_script="${WORKING_DIR}/scripts/kb-host-ready.sh"

  if [ "$DRY_RUN" = true ]; then
    echo "Would run: kb-host-ready.sh init-config (seed ~/.aiteamforge/host-ready.json, write-if-absent)"
    return 0
  fi

  if [ ! -f "$hr_script" ]; then
    print_warning "HOST-READY CONFIG: NOT PROVISIONED (kb-host-ready.sh not found at ${hr_script})"
    print_warning "  Run by hand once available: kb-host-ready.sh init-config"
    return 0
  fi

  local hr_out hr_rc
  if hr_out="$(AITEAMFORGE_DIR="${WORKING_DIR}" bash "$hr_script" init-config --quiet 2>&1)"; then
    hr_rc=0
  else
    hr_rc=$?
  fi

  if [ "$hr_rc" -eq 0 ]; then
    print_success "Host-ready config (kb-host-ready.sh init-config)"
  else
    print_warning "HOST-READY CONFIG: NOT PROVISIONED (kb-host-ready.sh init-config exited ${hr_rc})"
    if [ -n "$hr_out" ]; then
      echo "$hr_out" >&2
    fi
    print_warning "  Run by hand to resolve: kb-host-ready.sh init-config"
  fi
  return 0
}

# XACA-0161-002: reconcile the per-(team, terminal) ttyd terminal-bridge
# LaunchAgents. Placed AFTER update_runtime_helpers because that is what
# materializes scripts/kb-ttyd-bridge.sh onto an already-installed box; calling
# this before it would be a no-op on exactly the machines that need it.
#
# `reconcile` is level-triggered and a no-op when the feature is disabled, which
# is the default, so this is safe to run unconditionally on every box. An
# unwired reconciler is inert -- the XACA-0814 failure shape -- which is why
# this call exists rather than living only in the installer.
# XACA-1028: template SUBDIRECTORIES never reach an existing install.
#
# `aiteamforge setup` seeds the working dir once with
#   cp -r <framework>/share/templates  ->  $WORKING_DIR/templates
# (bin/aiteamforge-setup.sh). `aiteamforge upgrade` then never refreshes that
# tree: update_templates() only walks *.template FILES and copies them into
# $WORKING_DIR/config/. So a template subdirectory added to the tap AFTER a
# machine last ran setup can never arrive on that machine.
#
# terminal-bridge/ is exactly that case. Measured 2026-09-06 on both consumers:
# ~/aiteamforge/templates/ exists and holds aliases, claude, fleet-monitor,
# kanban and migration -- but NOT terminal-bridge, while the Cellar carries
# share/templates/terminal-bridge/ttyd-bridge-launchagent.template.plist. With
# nothing on disk to find, kb-ttyd-bridge.sh's resolver failed, update_ttyd_bridge
# aborted under `set -eo pipefail`, and the six phases after it never ran.
#
# Fixing the resolver alone does NOT fix that: update_ttyd_bridge invokes
# ${WORKING_DIR}/scripts/kb-ttyd-bridge.sh, so the resolver's self-dir is
# ~/aiteamforge/scripts and its correct candidate is ~/aiteamforge/templates/
# terminal-bridge/ -- which has to exist. This materialises it.
#
# Per-FILE refresh, matching the real XACA-0673 convention rather than the
# absent-only shape a first cut used here.
#
# Review finding, and it was right: update_runtime_helpers refreshes every
# target that already exists AND materialises the mandatory basenames when
# absent. It is not "create once, never touch again". An absent-only directory
# copy would mean a future content fix to a shipped template never reaches a
# consumer that already has the directory -- a narrower instance of exactly the
# staleness bug this ticket exists to fix. It also could not self-heal a partial
# copy: a directory that exists but is half-populated would satisfy an
# existence check forever.
#
# Refreshing per file fixes both: missing files are created (so a partial copy
# heals on the next run), and changed files are updated. Content-compared with
# `cmp -s` rather than mtime -- a git-sourced Cellar keeps checkout mtimes that
# can predate the installed copy, which is the same unsound test XACA-1095 had
# to remove from update_shell_helpers.
_xaca1028_mandatory_template_dirs() {
  cat <<'EOF'
terminal-bridge
EOF
}

update_template_dirs() {
  print_section "Materializing Template Directories"

  local src_root="${FRAMEWORK_DIR}/share/templates"
  local dst_root="${WORKING_DIR}/templates"

  if [ ! -d "$src_root" ]; then
    print_warning "Framework share/templates not found — skipping template-directory materialization"
    return 0
  fi

  local touched=0 d src dst f rel target
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    src="${src_root}/${d}"
    dst="${dst_root}/${d}"

    if [ ! -d "$src" ]; then
      print_warning "Shipped template directory missing from framework: ${d} (expected ${src})"
      continue
    fi

    while IFS= read -r f; do
      [ -n "$f" ] || continue
      rel="${f#${src}/}"
      target="${dst}/${rel}"

      # Up to date? Compare CONTENT, never mtime.
      if [ -f "$target" ] && cmp -s "$f" "$target"; then
        continue
      fi

      if [ "$DRY_RUN" = true ]; then
        echo "Would refresh template: templates/${d}/${rel}"
        touched=$((touched + 1))
        continue
      fi

      if mkdir -p "$(dirname "$target")" 2>/dev/null && cp "$f" "$target" 2>/dev/null; then
        print_success "Refreshed templates/${d}/${rel}"
        touched=$((touched + 1))
      else
        # Loud, not silent: update_ttyd_bridge runs immediately after this and
        # depends on the result. A silent skip here is what produced the
        # original six-phase abort.
        print_warning "Failed to write ${target} from ${f} — dependent steps may fail"
      fi
    done <<INNER_EOF
$(find "$src" -type f 2>/dev/null)
INNER_EOF
  done <<EOF
$(_xaca1028_mandatory_template_dirs)
EOF

  if [ "$touched" -eq 0 ]; then
    print_info "Template directories already up to date"
  fi
  return 0
}

# XACA-1916: refresh ${WORKING_DIR}/docs (~/aiteamforge/docs) from the keg's
# ${FRAMEWORK_DIR}/docs. bin/aiteamforge-setup.sh copies libexec/docs/* there
# ONCE, and nothing ever refreshed it, so every doc a consumer is pointed at
# under ~/aiteamforge/docs/ froze at install time. libexec/docs itself is the
# canonical copy (brew replaces it on every upgrade).
#
# Same per-file shape as update_template_dirs above (XACA-1028): compare
# CONTENT with cmp -s (never mtime), create missing files including nested
# ones, overwrite differing ones, leave identical ones alone. It NEVER deletes:
# telling "removed upstream" from "user-added" would need a shipped manifest,
# so a user's own notes in ~/aiteamforge/docs survive. A write failure warns
# loudly and the upgrade carries on; no framework docs/ is a warned no-op.
update_docs() {
  print_section "Refreshing Documentation"

  local src_root="${FRAMEWORK_DIR}/docs"
  local dst_root="${WORKING_DIR}/docs"

  if [ ! -d "$src_root" ]; then
    print_warning "Framework docs/ not found (${src_root}) — skipping docs refresh"
    return 0
  fi

  local touched=0 failed=0 f rel target
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#"${src_root}"/}"
    target="${dst_root}/${rel}"

    if [ -f "$target" ] && cmp -s "$f" "$target"; then
      continue
    fi

    if [ "$DRY_RUN" = true ]; then
      echo "Would refresh docs/${rel}"
      touched=$((touched + 1))
      continue
    fi

    if mkdir -p "$(dirname "$target")" 2>/dev/null && cp "$f" "$target" 2>/dev/null; then
      print_success "Refreshed docs/${rel}"
      touched=$((touched + 1))
    else
      print_warning "Failed to write ${target} from ${f} — ~/aiteamforge/docs may be stale"
      failed=$((failed + 1))
    fi
  done <<DOCS_EOF
$(find "$src_root" -type f -not -name '.DS_Store' 2>/dev/null | LC_ALL=C sort)
DOCS_EOF

  if [ "$touched" -eq 0 ] && [ "$failed" -eq 0 ]; then
    print_info "Docs already up to date"
  elif [ "$DRY_RUN" != true ] && [ "$touched" -gt 0 ]; then
    print_success "Refreshed ${touched} doc(s) in ${dst_root}"
  fi
  return 0
}

update_ttyd_bridge() {
  print_section "Terminal Bridge"
  local s="${WORKING_DIR}/scripts/kb-ttyd-bridge.sh"
  [ -x "$s" ] || return 0
  if [ "$DRY_RUN" = true ]; then "$s" reconcile --dry-run; else "$s" reconcile; fi
}

# XACA-0925: Persona-content refresh on the UPGRADE path.
#
# `aiteamforge upgrade` had NO function that ever refreshed persona CONTENT —
# same bug class as XACA-0558/0608/0673/0751/0761/0771 documented throughout
# this file: install-time provisioning the upgrade path never learned about.
# install-team.sh copies share/personas/<team>/agents/*.md into the working
# dir at INSTALL time only; nothing in the 20+ update_* run sequence ever
# touched it again. Measured on darren-m4-mini after 0.17.8 -> 0.18.0: 9 of 11
# teams stale, 54 files — 48 of them the XACA-0671 realignment (tap commit
# 514b543) that shipped in a release but never reached a single already-
# installed consumer box. update_claude_hooks (below) deliberately does NOT
# call install_claude_config() for the same reason a full persona re-install
# is wrong here — that would also touch settings.json/skills/tmux.conf/etc.
# This function's job is ONLY persona-agent content.
#
# ── Why cmp, never mtime (read before "simplifying" this to `-nt`) ──────────
# kb-sync-personas re-stamps its copies with TODAY'S date every time it syncs
# (see ~/dev-team/scripts/kb-sync-personas's .synced-from-master marker /
# re-copy path) — recency is therefore not evidence of freshness, it is
# evidence of "something touched this file recently," which is poisoned
# information for exactly the boxes this function exists to fix. This file
# already reached the identical conclusion for a DIFFERENT class of rewritten
# file at update_team_scripts' comment (see ~695-697 above): "the on-disk copy
# diverges from source by design ... an mtime/-nt guard would either always
# trip or never trip depending on clock skew." `cmp -s` compares byte content,
# which is the only signal that cannot be fooled by a re-stamp. This will look
# like over-caution to a future reader reaching for `-nt` — it is not; mtime
# is actively poisoned in this exact code path.
#
# ── Design (deliberately UNCONDITIONAL, no modification detection) ─────────
#   • The 54 stale files DIFFER from the Cellar version — that difference IS
#     the staleness this ticket fixes. Any "skip if the working-dir copy was
#     modified" rule classifies every one of the 54 as user-modified (a byte
#     difference from Cellar is exactly what "modified" would test for) and
#     skips every one — an inert fix that reports success while changing
#     nothing. bin/aiteamforge-setup.sh:1266 already clobbers these same files
#     unconditionally on `setup --upgrade`; this closes the sibling-drift gap
#     on the `aiteamforge upgrade` path, it does not introduce new behavior.
#   • `cmp -s` is used ONLY to decide (a) whether a given team's persona set
#     has ANY work to do, and (b) whether to back up before writing — NEVER to
#     selectively skip an individual file within a team that IS being
#     refreshed. Once any file in a team's set differs, the whole team's
#     *.md set is re-copied together (matching install-team.sh's own
#     `cp -R .../* $TEAM_DIR/personas/` whole-directory semantics) rather than
#     a file-by-file selective sync that could drift the set out of lockstep.
#   • Backup is OUT OF TREE, at ~/aiteamforge-backups/personas/<team>/<ts>/ —
#     never a sidecar inside personas/agents/ itself, because install-team.sh
#     (:882/:906 and its own re-invocations) programmatically enumerates that
#     directory's contents; a stray backup file inside it would be picked up
#     as if it were a real persona. Only taken when there is something to
#     preserve (dest already exists and is non-empty) and only once per team
#     per run, before that team's first write.
#   • Never deletes. A working-dir file with no shipped counterpart survives,
#     reported as one summary warning per team (orphan reaping is deliberately
#     deferred to a follow-up ticket).
#   • Teams with NO working-dir persona dir at all (dns, mainevent — container-
#     layout teams whose persona dir was never materialized) are CREATED, not
#     skipped: a missing destination file always registers as "differs" in the
#     cmp gate above, which routes through the same write path that creates
#     the directory. This mirrors the _xaca0673_mandatory_materialize_basenames
#     precedent above (update_runtime_helpers) — materialize even when absent,
#     for a set the box is actually entitled to, rather than the
#     update_aux_scripts/update_team_scripts convention of "refresh only what
#     already exists."
#   • Team enumeration is get_configured_teams() (libexec/lib/config.sh),
#     which reads `.teams[]` from ${WORKING_DIR}/.aiteamforge-config — the
#     SAME source bin/aiteamforge-setup.sh's upgrade-hydration block (~line
#     616) treats as authoritative for "teams this box actually installed."
#     Deliberately NOT a glob over share/personas/*/ — that would materialize
#     persona trees for teams the user never installed.
#
# ── Destination (verified, not assumed) ─────────────────────────────────────
# install-team.sh writes personas to TWO places: unconditionally to
# $AITEAMFORGE_DIR/$TEAM_ID/personas/ (:882) and, only when it would not
# pollute a git work tree or duplicate a nested path, to
# $TEAM_WORKING_DIR/personas/ (:906, guarded at :899). This function refreshes
# ONLY the first, unconditional destination: ${WORKING_DIR}/<team>/personas/
# agents/. get_working_dir() (libexec/lib/config.sh) resolves to the exact
# same value install-team.sh's $AITEAMFORGE_DIR does
# (`${AITEAMFORGE_DIR:-$HOME/aiteamforge}`), and it is the path
# share/scripts/deploy-worktree-personas.sh:516 actually reads
# (`${AITEAMFORGE_DIR:-$HOME/aiteamforge}/<team>/personas/agents` — the
# primary source deploy-worktree-personas.sh looks for before falling back to
# the dev-machine kb-sync-personas path). The second, TEAM_WORKING_DIR
# destination is intentionally NOT refreshed here: reaching it correctly
# requires sourcing each team's conf for TEAM_WORKING_DIR and re-deriving the
# identical/nested-path/git-work-tree guard at install-team.sh:899 (the guard
# that stops the installer from clobbering a dev checkout) — meaningful
# additional scope this ticket's contract explicitly scoped out ("at minimum"
# the deploy-worktree-personas.sh-read path). Left for a follow-up if that
# second destination is later found to matter in practice.
#
# ── Ordering ─────────────────────────────────────────────────────────────
# Runs AFTER update_aux_scripts, which owns deploy-worktree-personas.sh — the
# primary CONSUMER of the directory this function refreshes. Refreshing
# persona content before its deployer script is current would push new
# content through an old deployer. Runs AFTER update_runtime_helpers and
# BEFORE update_claude_hooks in the run sequence below.
#
# ── Fail-soft ────────────────────────────────────────────────────────────
# This runs unattended via the nightly auto-upgrade LaunchAgent. One team's
# failure must not abort the upgrade. _xaca0925_refresh_team_personas is
# invoked as the direct condition of `if !`, which — verified under this
# repo's target /bin/bash 3.2 — suppresses `set -e` for the ENTIRE function
# body (not just the top-level call), so an internal mkdir/cp failure cannot
# kill the parent upgrade script; the caller catches the non-zero return and
# continues to the next team.

# Validate a team id before it is interpolated into any src/dest/backup path
# (XACA-0925-017). Deliberately a `case` glob, not `[[ =~ ]]`, for consistency
# with this file's other team-id handling.
_xaca0925_valid_team_id() {
  case "$1" in
    '') return 1 ;;
    *[!A-Za-z0-9_-]*) return 1 ;;
    *) return 0 ;;
  esac
}

# ── Failed-backup cleanup (XACA-0925-022) ───────────────────────────────────
# A backup that fails partway (mkdir succeeds but cp -R fails, or mkdir
# itself fails after creating some ancestor dirs) can leave behind the
# timestamped backup_dir with zero files in it — indistinguishable, by a
# directory listing alone, from a genuine (if coincidentally empty) backup.
# Left in place, it consumes one of _xaca0925_prune_persona_backups's
# keep=10 slots exactly like a real one, so a persistently failing nightly
# run fills the retention window with empties and the next successful prune
# can evict real restore points to make room. Same defect CLASS as 014/018/
# 019/020: an error state must never be left looking like a legitimate one.
#
# Deliberately conservative: removes ONLY the exact $backup_dir path the
# caller just constructed for THIS invocation (never a glob, never anything
# pre-existing), and ONLY when it is confirmed to contain no regular files
# anywhere within it. A backup that partially succeeded (some files copied
# before the failure) is left in place rather than guessed at — a partial
# backup might still be useful for manual recovery, and this ticket's
# principle throughout is "don't silently discard evidence of what actually
# happened."
_xaca0925_cleanup_failed_backup_if_empty() {
  local dir="$1"
  [ -n "$dir" ] || return 0
  [ -d "$dir" ] || return 0
  # Same class as 018/021, applied to code that runs `rm -rf`: if we cannot
  # INSPECT the directory, `find` emits nothing and its failure is swallowed by
  # 2>/dev/null — which would read as "empty" and delete it. An uninspectable
  # directory is an error to leave alone, never an empty set to act on. Leaving
  # a stray empty dir behind is strictly cheaper than deleting on bad evidence.
  [ -r "$dir" ] || return 0
  if [ -z "$(find "$dir" -type f -print -quit 2>/dev/null)" ]; then
    rm -rf "$dir"
  fi
}

# ── Backup retention (XACA-0925-016) ────────────────────────────────────────
# ~/aiteamforge-backups/personas/<team>/<ts>/ had no pruning: a box whose
# personas legitimately diverge every night accumulates one new timestamped
# directory per team per run, unbounded. kanban-backup.py (prune_backups())
# already solves an analogous problem with tiered hourly/daily/weekly/monthly
# retention — but that shape is sized for a much higher-frequency backup
# stream. This function's backups are taken at most once per team per
# DIFFERING upgrade run, not on a fixed clock, so a single "keep the N most
# recent" tier is simpler and sufficient; N is a local constant below rather
# than reinventing kanban-backup.py's tiering for a cardinality this low.
# Must be a no-op (not an error) when the team's backup root doesn't exist
# yet, and must NEVER touch anything outside that one team's backup root.
_xaca0925_prune_persona_backups() {
  local team="$1"
  local keep=10   # keep the 10 most recent timestamped backups per team
  local team_backup_root="${HOME}/aiteamforge-backups/personas/${team}"

  [ -d "$team_backup_root" ] || return 0

  local -a ts_dirs=()
  local d
  for d in "$team_backup_root"/*/; do
    [ -d "$d" ] || continue
    ts_dirs+=("${d%/}")
  done

  local n=${#ts_dirs[@]}
  [ "$n" -le "$keep" ] && return 0

  # YYYYMMDD-HHMMSS names sort lexically == chronologically; oldest first.
  local -a sorted=()
  while IFS= read -r d; do
    sorted+=("$d")
  done < <(printf '%s\n' "${ts_dirs[@]}" | sort)

  local to_remove=$((n - keep))
  local i=0 victim
  while [ $i -lt $to_remove ]; do
    victim="${sorted[$i]}"
    # Never touch anything outside this team's own backup root, even on an
    # unexpected sort/glob result.
    case "$victim" in
      "${team_backup_root}"/*) rm -rf "$victim" ;;
      *) print_warning "[${team}] Retention pruning skipped a path outside ${team_backup_root}: ${victim}" ;;
    esac
    i=$((i + 1))
  done
}

# Refresh one team's persona-agent content. Sets the caller-visible globals
# _XACA0925_TEAM_UPDATED (count of files ACTUALLY (re)written this run — not
# the attempted count, see XACA-0925-015) and _XACA0925_TEAM_ORPHANS (count
# of working-dir .md files with no shipped counterpart) before returning.
#
# Return value (XACA-0925-013/015 — this changed from "always 0"): returns 1
# when this team's refresh did not complete cleanly — a malformed team id is
# NOT one of these cases (that's a deliberate skip, see XACA-0925-017, and
# still returns 0), but a failed backup, a failed mkdir, or any failed
# per-file cp all are. The original "always returns 0" contract silently
# reported success while a partially-written or entirely-unwritten team
# looked identical to a fully-refreshed one in the log — the exact failure
# shape this ticket exists to fix, reproduced one level down inside its own
# fix (confirmed by reproduction: chmod 444 one dest file, the old code
# printed "Updated N persona file(s)" and returned 0 while that file stayed
# stale). The fail-soft `if !` wrapper at the call site is what turns this
# into a LIVE per-team skip instead of an abort of the whole upgrade — see
# "Fail-soft" above.
_xaca0925_refresh_team_personas() {
  local team="$1"

  _XACA0925_TEAM_UPDATED=0
  _XACA0925_TEAM_ORPHANS=0

  # XACA-0925-017: defense-in-depth path-safety guard. Team ids come from
  # .aiteamforge-config and are interpolated into src/dest/backup paths
  # below without prior validation. Traversal is heavily mitigated already
  # (would also need a matching share/personas/<id>/agents source dir AND
  # $HOME write access), so this is defense-in-depth, not a closed exploit —
  # but a corrupted/hand-edited config value should never reach a path
  # construction unchecked. A non-conforming id is a deliberate SKIP (return
  # 0), not a failure.
  if ! _xaca0925_valid_team_id "$team"; then
    print_warning "[${team}] Team id contains characters outside [A-Za-z0-9_-] — skipping persona refresh (path-safety guard)"
    return 0
  fi

  local src="${_XACA0925_PERSONAS_SOURCE_ROOT}/${team}/agents"
  local dest="${WORKING_DIR}/${team}/personas/agents"

  if [ ! -d "$src" ]; then
    print_info "[${team}] No shipped personas for this team — skipping"
    return 0
  fi

  # XACA-0925-014/019: an unreadable OR non-traversable source dir must NOT
  # log identically to a genuinely empty one — a permissions fault silently
  # masquerading as "no personas shipped" is a real fault hidden behind an
  # intentional-looking message. -r alone is not enough: a dir at mode 0600
  # (readable, not searchable) passes `-r`, but the glob below (`"$src"/*.md`)
  # then has `[ -f "$f" ]` fail for every entry because stat()/open() on a
  # path INSIDE a directory needs the SEARCH (execute) bit on that directory,
  # not the read bit — read only permits listing names via readdir(), not
  # resolving them. Reproduced: mode 0600 fell through both guards straight
  # to the generic "No .md persona files shipped" empty-set message, which is
  # verbatim the masquerade this guard exists to prevent, reached through a
  # different bit. Check both.
  if [ ! -r "$src" ] || [ ! -x "$src" ]; then
    print_warning "[${team}] Shipped persona source directory exists but is not readable/accessible (permission denied) — skipping"
    return 0
  fi

  local -a src_files=()
  local f name
  for f in "$src"/*.md; do
    [ -f "$f" ] || continue
    src_files+=("$f")
  done

  if [ ${#src_files[@]} -eq 0 ]; then
    print_info "[${team}] No .md persona files shipped for this team — skipping"
    return 0
  fi

  # Orphan detection (report-only; never deletes; safe to compute under
  # --dry-run since nothing here writes).
  if [ -d "$dest" ]; then
    local dfile dname
    for dfile in "$dest"/*.md; do
      [ -f "$dfile" ] || continue
      dname="$(basename "$dfile")"
      [ -f "${src}/${dname}" ] || _XACA0925_TEAM_ORPHANS=$((_XACA0925_TEAM_ORPHANS + 1))
    done
  fi

  # Diff gate: cmp -s ONLY (never mtime — see header comment above). Decides
  # ONLY whether this team's set has any work to do / needs a backup first —
  # never used to selectively skip an individual file below.
  local any_diff=false
  for f in "${src_files[@]}"; do
    name="$(basename "$f")"
    if [ ! -f "${dest}/${name}" ] || ! cmp -s "$f" "${dest}/${name}"; then
      any_diff=true
      break
    fi
  done

  if [ "$any_diff" = false ]; then
    return 0   # idempotent no-op: content already current, no backup, no write
  fi

  # XACA-0925-018: an UNREADABLE dest must abort before the gate below, not
  # fall through it. `ls -A` on a permission-denied directory emits nothing and
  # fails silently (stderr suppressed), so it is indistinguishable from a
  # genuinely empty dir — the whole backup block is then SKIPPED and execution
  # reaches the write anyway, clobbering user content with no backup and a
  # "Updated N persona file(s)" success message. That defeats the 013/015 guard
  # below before it can ever fire: the backup does not FAIL, it is never
  # ATTEMPTED. Reproduced at mode 0300. Symmetric with the src-side readability
  # check (XACA-0925-014/019) — an unreadable directory is an error to report,
  # never an empty set to proceed past.
  #
  # XACA-0925-019 follow-up — does dest need an -x (search) check too, the way
  # src does? Investigated empirically (macOS/BSD `ls`, `cp -R`): unlike a
  # fully unreadable dest (mode 0300, no read bit), a dest that is readable
  # but not searchable (mode 0600) does NOT fool the `ls -A` non-empty gate
  # below — `ls -A` on 0600 still emits the entry names on stdout (readdir()
  # only needs the read bit; it errors on the *stat* pass, after already
  # having printed the names, so `$(ls -A "$dest" 2>/dev/null)` is non-empty).
  # So execution correctly proceeds to attempt the backup rather than skipping
  # it outright — the specific "reads as empty, backup never attempted"
  # masquerade this guard exists for does NOT reproduce for a missing -x bit.
  # What DOES happen instead: `cp -R "$dest" "${backup_dir}/agents"` fails
  # (it needs the search bit on dest to open() each entry by name), which the
  # existing 013/015 `if ! cp -R ...; then return 1` guard below already
  # catches and fails closed on. So a missing -x bit on dest is NOT the same
  # silent-masquerade defect as 018 — but checking it explicitly here, before
  # ever calling mkdir/cp, gives a precise diagnostic instead of a generic
  # "Backup ... failed partway", and avoids creating a doomed backup_dir in
  # the first place (see XACA-0925-022 below for why a doomed/failed backup
  # dir is itself a problem). Included for that reason, and for symmetry with
  # the src-side check.
  if [ -d "$dest" ] && { [ ! -r "$dest" ] || [ ! -x "$dest" ]; }; then
    print_warning "[${team}] Destination ${dest} exists but is not readable/accessible — cannot inspect or back up the existing personas; refusing to overwrite without a successful backup; skipping this team"
    return 1
  fi

  # XACA-0925-020: this guard must run BEFORE the DRY_RUN early return below,
  # not after. A `--dry-run` invocation against an unreadable/non-searchable
  # dest used to sail past this check (it was below the DRY_RUN return) and
  # print "Would update N persona file(s)" — a preview claiming success for
  # exactly the case where a real run aborts with rc=1. A preview that
  # contradicts what it previews is worse than no preview at all.
  if [ "$DRY_RUN" = true ]; then
    print_info "Would update ${#src_files[@]} persona file(s) for ${team}"
    _XACA0925_TEAM_UPDATED=${#src_files[@]}
    return 0
  fi

  # Backup BEFORE the first write, only if there is something to preserve.
  # XACA-0925-013/015: the backup IS the safety property the unconditional-
  # clobber design (see header comment above) rests on. If it fails, do NOT
  # proceed to overwrite — on an unattended nightly run that would be
  # unrecoverable data loss with no way back.
  if [ -d "$dest" ] && [ -n "$(ls -A "$dest" 2>/dev/null)" ]; then
    local backup_dir
    backup_dir="${HOME}/aiteamforge-backups/personas/${team}/$(date +%Y%m%d-%H%M%S)"
    if ! mkdir -p "$backup_dir"; then
      print_warning "[${team}] Could not create backup directory ${backup_dir} — refusing to overwrite personas without a successful backup; skipping this team"
      _xaca0925_cleanup_failed_backup_if_empty "$backup_dir"
      return 1
    fi
    if ! cp -R "$dest" "${backup_dir}/agents"; then
      print_warning "[${team}] Backup to ${backup_dir}/agents failed partway — refusing to overwrite personas without a successful backup; skipping this team"
      _xaca0925_cleanup_failed_backup_if_empty "$backup_dir"
      return 1
    fi
    print_info "[${team}] Backed up existing personas to ${backup_dir}/agents"
    _xaca0925_prune_persona_backups "$team"
  fi

  if ! mkdir -p "$dest"; then
    print_warning "[${team}] Could not create destination directory ${dest} — persona refresh failed for this team"
    return 1
  fi

  # XACA-0925-013/015: check every write, count only ACTUAL successes (never
  # the attempted count), and never print a success message when a write
  # failed.
  local written=0
  local any_write_failed=false
  for f in "${src_files[@]}"; do
    name="$(basename "$f")"
    if cp "$f" "${dest}/${name}"; then
      written=$((written + 1))
    else
      any_write_failed=true
      print_warning "[${team}] Failed to write ${name} to ${dest}"
    fi
  done
  _XACA0925_TEAM_UPDATED=${written}

  if [ "$any_write_failed" = true ]; then
    print_warning "[${team}] Persona refresh incomplete for this team — ${written}/${#src_files[@]} file(s) actually written"
    return 1
  fi

  print_success "[${team}] Updated ${written} persona file(s)"
  return 0
}

# ---------------------------------------------------------------------------
# PROMPT_REFRESH_TEAMS / update_team_prompts (XACA-1296-020)
#
# install-team.sh (:2122-2153) seeds share/personas/<team>/prompts/*.txt into
# ${TEAM_DIR}/scripts/prompts/ (cc-aliases reads
# <AITEAMFORGE_DIR>/<team>/scripts/prompts/<team>-<terminal>-prompt.txt at
# launch) — but ONLY at first install; it never reruns for an
# already-installed team. Nothing on the upgrade path refreshed it either:
# update_team_personas()/_xaca0925_refresh_team_personas() above refreshes
# only personas/agents/*.md. So a shipped prompt fix (e.g. XACA-1296's own
# scope-rule wording) froze at whatever content existed at install time on
# every already-installed machine, forever. This closes that gap.
#
# SCOPED TO SPACEDOCK ONLY, deliberately — this is not "every team's prompts,
# minus the ones we haven't gotten to yet." sync-tap.sh mirrors
# spacedock/scripts/prompts/ into the tap's share/personas/spacedock/prompts/
# and explicitly leaves every other team's tap-shipped prompt un-mirrored and
# free to drift from its dev-team canonical (see the XACA-0853 correction
# comment above sync-tap.sh's `share/personas/<team>/agents (XACA-0671)`
# loop). Refreshing an un-mirrored team's prompts here would silently start
# enforcing a freshness guarantee sync-tap.sh never promised for that team —
# a behaviour change for every team but spacedock smuggled in under a
# spacedock-scoped bugfix, not something this ticket's contract covers.
#
# PROMPT_REFRESH_TEAMS is the one-token knob for adding a team later: append
# its id here AND extend sync-tap.sh's spacedock-only `sync_dir` call to
# include it in the SAME change — the two lists describe the same promise
# (tap prompt content stays current with canonical) from two ends of the
# pipe, and they must move together or one end silently stops backing the
# other's claim.
PROMPT_REFRESH_TEAMS=(spacedock)

# Refresh one team's shipped .txt prompt content into its already-installed
# scripts/prompts/ dir. Mirrors _xaca0925_refresh_team_personas()'s
# conventions (cmp-based diff gate, DRY_RUN honored, fail-soft per team,
# report only actually-written counts) with one deliberate difference: NO
# BACKUP. install-team.sh's own prompt-seed step (:2122-2153, the only other
# writer of this destination) does not back these files up before
# overwriting either — prompts are generated tap content mirrored verbatim
# from canonical, never hand-edited in place on a consumer machine, so there
# is nothing local to preserve. Backing them up here would imply a
# local-edit-preservation guarantee this destination has never actually had.
#
# Sets the caller-visible global _XACA1296_TEAM_UPDATED (count of files
# ACTUALLY (re)written this run) before returning. Returns 1 when the
# refresh did not complete cleanly (failed mkdir or any failed per-file cp) —
# a malformed team id or an absent/unreadable source or dest is a deliberate
# skip (return 0), matching _xaca0925_refresh_team_personas's own return
# contract.
_xaca1296_refresh_team_prompts() {
  local team="$1"

  _XACA1296_TEAM_UPDATED=0

  # Defense-in-depth path-safety guard, same convention as
  # _xaca0925_valid_team_id's caller (XACA-0925-017) — PROMPT_REFRESH_TEAMS is
  # a fixed literal today, but this function's contract should not silently
  # depend on that staying true.
  if ! _xaca0925_valid_team_id "$team"; then
    print_warning "[${team}] Team id contains characters outside [A-Za-z0-9_-] — skipping prompt refresh (path-safety guard)"
    return 0
  fi

  # "Installed" means the team's own dir exists — matches install-team.sh's
  # TEAM_DIR="$AITEAMFORGE_DIR/$TEAM_ID". Upgrade never creates a team (see
  # update_team_personas's header comment on the same invariant); a team that
  # was never installed here gets no scripts/prompts/ dir materialized by
  # this function either.
  local team_dir="${WORKING_DIR}/${team}"
  if [ ! -d "$team_dir" ]; then
    print_info "[${team}] Team not installed on this machine (no ${team_dir}) — skipping prompt refresh; upgrade never creates a team"
    return 0
  fi

  local src="${FRAMEWORK_DIR}/share/personas/${team}/prompts"
  local dest="${team_dir}/scripts/prompts"

  if [ ! -d "$src" ]; then
    print_info "[${team}] No shipped prompts for this team — skipping"
    return 0
  fi
  if [ ! -r "$src" ] || [ ! -x "$src" ]; then
    print_warning "[${team}] Shipped prompt source directory exists but is not readable/accessible (permission denied) — skipping"
    return 0
  fi

  local -a src_files=()
  local f name
  for f in "$src"/*.txt; do
    [ -f "$f" ] || continue
    src_files+=("$f")
  done

  if [ ${#src_files[@]} -eq 0 ]; then
    print_info "[${team}] No .txt prompt files shipped for this team — skipping"
    return 0
  fi

  # Diff gate: cmp -s ONLY (never mtime). Decides only whether this team has
  # any work to do this run — never used to selectively skip an individual
  # file in the write loop below.
  local any_diff=false
  for f in "${src_files[@]}"; do
    name="$(basename "$f")"
    if [ ! -f "${dest}/${name}" ] || ! cmp -s "$f" "${dest}/${name}"; then
      any_diff=true
      break
    fi
  done

  if [ "$any_diff" = false ]; then
    return 0   # idempotent no-op: content already current, nothing to write
  fi

  if [ "$DRY_RUN" = true ]; then
    print_info "Would update ${#src_files[@]} prompt file(s) for ${team}"
    _XACA1296_TEAM_UPDATED=${#src_files[@]}
    return 0
  fi

  if ! mkdir -p "$dest"; then
    print_warning "[${team}] Could not create destination directory ${dest} — prompt refresh failed for this team"
    return 1
  fi

  local written=0
  local any_write_failed=false
  for f in "${src_files[@]}"; do
    name="$(basename "$f")"
    if cp "$f" "${dest}/${name}"; then
      written=$((written + 1))
    else
      any_write_failed=true
      print_warning "[${team}] Failed to write ${name} to ${dest}"
    fi
  done
  _XACA1296_TEAM_UPDATED=${written}

  if [ "$any_write_failed" = true ]; then
    print_warning "[${team}] Prompt refresh incomplete for this team — ${written}/${#src_files[@]} file(s) actually written"
    return 1
  fi

  print_success "[${team}] Updated ${written} prompt file(s)"
  return 0
}

update_team_prompts() {
  print_section "Updating Team Prompts"

  local _xaca1296_prompts_source_root="${FRAMEWORK_DIR}/share/personas"
  if [ ! -d "$_xaca1296_prompts_source_root" ]; then
    print_warning "Framework share/personas not found — skipping prompt refresh"
    return 0
  fi

  local total_updated=0
  local team
  for team in "${PROMPT_REFRESH_TEAMS[@]}"; do
    if ! _xaca1296_refresh_team_prompts "$team"; then
      print_warning "[${team}] Prompt refresh did not complete cleanly — continuing with remaining teams (fail-soft; see warning above for detail)"
    fi
    total_updated=$((total_updated + _XACA1296_TEAM_UPDATED))
  done

  if [ $total_updated -eq 0 ]; then
    print_success "All team prompts up to date"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would update ${total_updated} prompt file(s) across refreshed teams"
  else
    print_success "Updated ${total_updated} prompt file(s) across refreshed teams"
  fi
}

# ---------------------------------------------------------------------------
# _xaca0931_load_persona_targets
#
# DELIBERATELY CALLED TWICE PER UPGRADE RUN (once from update_team_personas,
# once from deploy_team_personas_to_projects) — this is not an oversight, and
# it should not be "optimised" into a single cached enumeration (raised and
# considered as a review finding on PR #861).
#
# WHY: the two calls BRACKET the source-repair step. update_team_personas can
# CREATE a team's working-dir persona source directory that did not exist when
# the first enumeration ran (the dns/mainevent case in XACA-0925, and any
# discovered-but-unconfigured team here). A cached first result is therefore a
# pre-repair view of the filesystem, and acting on it in the deploy phase is a
# stale-read bug in a function whose entire job is deciding what to overwrite.
# Re-enumerating costs one git-root walk over a handful of project dirs; a
# stale cache costs correctness on exactly the targets this ticket exists for.
#
# Secondary reason: this file's target-enumeration path already shipped one
# subshell-visibility defect (a global assigned inside a process-substitution
# subshell never reaching the caller — why pt_enumerate_targets communicates
# its uninspectable count via a stdout trailer line instead of a variable).
# Adding cache state shared across two top-level phases reopens that class.
#
# Call pt_enumerate_targets (lib/persona-targets.sh) and parse its output into
# two globals: _XACA0931_TARGETS (array of "team<TAB>project_dir<TAB>mode"
# elements — mode is "git" or "flat", XACA-1305) and
# _XACA0931_TARGETS_UNINSPECTABLE (count).
#
# WHY THIS PARSING LIVES HERE AND NOT INSIDE THE LIB: pt_enumerate_targets is
# invoked via `< <(pt_enumerate_targets ...)` (process substitution) so it can
# stream — but that means it runs in a SUBSHELL, and any global variable it
# assigned internally would never be visible to this shell (see
# persona-targets.sh's header for the full explanation). It multiplexes its
# uninspectable count onto stdout instead, as a final "#UNINSPECTABLE\t<N>"
# line. This helper is the single place in this file that un-multiplexes it,
# so update_team_personas() and deploy_team_personas_to_projects() (both
# XACA-0931-002) don't each carry their own copy of that parsing.
#
# XACA-1305: a missing 3rd column (a defensive caller, or a hypothetical
# older enumerator build) defaults to "git" — the only mode this consumer
# ever routed to before this ticket, so that default is both safe and
# backward compatible.
# ---------------------------------------------------------------------------
_xaca0931_load_persona_targets() {
  _XACA0931_TARGETS=()
  _XACA0931_TARGETS_UNINSPECTABLE=0
  local _key _val _mode
  while IFS=$'\t' read -r _key _val _mode; do
    [ -n "$_key" ] || continue
    if [ "$_key" = "#UNINSPECTABLE" ]; then
      case "$_val" in
        ''|*[!0-9]*) _XACA0931_TARGETS_UNINSPECTABLE=0 ;;
        *)           _XACA0931_TARGETS_UNINSPECTABLE="$_val" ;;
      esac
      continue
    fi
    _XACA0931_TARGETS+=("${_key}"$'\t'"${_val}"$'\t'"${_mode:-git}")
  done < <(pt_enumerate_targets "$FRAMEWORK_DIR")
}

# ---------------------------------------------------------------------------
# XACA-1268 — hosted-group predicate helpers
#
# Binding decision: kanban/plans/XACA-1268/XACA-1268-002-create-semantics-decision.md.
# This is an ENUMERATION extension, not a new create path. It computes which
# persona GROUP source directories (${WORKING_DIR}/<group>/personas/agents)
# some shipped consumer on THIS machine will actually read, and hands the
# resulting group ids to update_team_personas()'s EXISTING `teams[]` loop —
# _xaca0925_refresh_team_personas() already creates the destination fresh
# from the Cellar when it does not yet exist (see that function's call-site
# comment a few lines below). No mkdir/cp is added here.
#
# TWO RAILS, because two different shipped things read this directory and
# they key on different questions (-002 §"The hosted-group predicate"):
#   Rail 1 — kb-sync-personas in consumer mode. Reads the SHARED group for
#            a deployment (e.g. `mainevent` for an ios/android/firebase/
#            command team), gated on that tool's own _is_hosted_here()
#            semantics (registry working_dir expands, exists, and is/
#            contains a real git work tree).
#   Rail 2 — the upgrade's own deploy_team_personas_to_projects /
#            deploy_flat_team_personas steps. Reads a team's OWN group,
#            gated on the XACA-0862-005/021 proof-of-install pair
#            (working_dir isdir() AND kanban_dir isdir()).
# Using one predicate for both is the sibling-heuristic-drift failure in
# its purest form (-002 §"Option D") — a create rule and a read rule
# answering different questions while appearing to agree. Keep them apart.
# ---------------------------------------------------------------------------

# Pure-shell $HOME/${HOME} + leading-~ expansion — deliberately NOT envsubst.
# MEASURED (XACA-1268-002 fail-closed matrix row 9): kb-sync-personas' own
# _expand_path() pipes through envsubst, which is ABSENT from a non-login
# PATH (/usr/bin:/bin:/usr/sbin:/sbin, measured on M4Mini) and resolves only
# under a login shell (/opt/homebrew/bin/envsubst) — exactly the shell a
# launchd-driven auto-upgrade does NOT run under. A borrowed envsubst
# dependency here would silently expand every ~/$VAR path to an empty
# string, and every downstream isdir()/git-root test would then read as
# "not hosted" — the identical silent-empty-set failure this whole ticket
# exists to close, reopened one call deeper. Only $HOME/${HOME} and a
# leading ~ are handled: those are the only variable references this
# codebase's own registry/manifest writers ever emit (mirrors
# _aiteamforge_org_expand_home()'s identical scope in
# lib/aiteamforge-org-paths.sh). Anything else left containing a literal
# '~' or '$' after this pass simply fails the isdir() test that follows —
# the correct fail-CLOSED outcome (an unexpandable reference is not a
# directory), never a crash.
_xaca1268_expand_path() {
  local p="$1"
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="${HOME}${p#\~}" ;;
  esac
  p="${p//\$\{HOME\}/$HOME}"
  p="${p//\$HOME/$HOME}"
  printf '%s' "$p"
}

# Distinguish "does not exist" from "exists but is not accessible" for a
# directory path — the identical rule _xaca0925_refresh_team_personas
# already applies to its own src (XACA-0925-014/019) and dest (018/019): an
# unreadable directory is an error to report, never an empty set to proceed
# past as though it simply were not there. Echoes: ok | absent | unreadable.
# Always returns 0 — safe to call unguarded under `set -eo pipefail`.
_xaca1268_dir_state() {
  local p="$1"
  if [ -z "$p" ] || [ ! -d "$p" ]; then
    printf 'absent'
    return 0
  fi
  if [ ! -r "$p" ] || [ ! -x "$p" ]; then
    printf 'unreadable'
    return 0
  fi
  printf 'ok'
  return 0
}

# Boolean-by-exit-code: does $1 either *contain* a real git work tree, or
# *is* one itself? Mirrors share/scripts/kb-sync-personas' _resolve_git_roots()
# closely enough for a yes/no answer (Rail 1 only ever needs "is this
# hosted", never the list of roots) — same two cases, same order. Loop-local
# declared BEFORE its for loop, not inside the body (k501 zsh precedent: a
# `local x=v` INSIDE a loop body prints to stdout on the 2nd+ iteration —
# see _resolve_git_roots' own comment for the fuller explanation).
_xaca1268_has_git_root() {
  local container="$1"
  if [ -z "$container" ] || [ ! -d "$container" ]; then
    return 1
  fi
  if git -C "$container" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return 0
  fi
  local child
  for child in "$container"/*/; do
    [ -d "$child" ] || continue
    [ -e "${child}.git" ] || continue
    if git -C "$child" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# Longest-prefix match of $1 against the tap-shipped share/teams/*.conf
# basenames — the SAME algorithm already used at the connect-script call
# site above (search this file for "best_team"), generalised into a
# function so both that call site's semantics and Rail 2 here stay in
# lock-step without a second, drifting copy of the matching rule.
# "<team>" exact, or "<team>-<rest>"; longest basename wins. Echoes the
# winning basename, or nothing if no conf matches. Always returns 0.
_xaca1268_best_conf_team() {
  local slug="$1" confs_dir="$2"
  local conf team_id best=""
  for conf in "$confs_dir"/*.conf; do
    [ -f "$conf" ] || continue
    team_id="$(basename "$conf" .conf)"
    if [ "$slug" = "$team_id" ] || [ "${slug#"${team_id}-"}" != "$slug" ]; then
      if [ "${#team_id}" -gt "${#best}" ]; then
        best="$team_id"
      fi
    fi
  done
  printf '%s' "$best"
  return 0
}

# Load ${FRAMEWORK_DIR}/share/scripts/personas-manifest.json (the CELLAR
# copy — update_personas_manifest() runs earlier in this SAME pass, but the
# Cellar copy is authoritative and cannot be stale relative to the run in
# progress) into a flat "<team>\t<group1> <group2> ..." row list.
#
# jq preferred, python3 fallback — same priority order as
# _aiteamforge_get_field() (jq is a hard Formula dependency, always present
# on a brew-installed consumer; python3 is kept as the fallback).
#
# Sets (never unset on any path — always defined, even on failure):
#   _XACA1268_MANIFEST_STATE  — ok | absent | unparseable | no-json-tool
#   _XACA1268_MANIFEST_ROWS   — array of "<team>\t<groups space-separated>"
#
# Row 2 vs row 3 of the fail-closed matrix MUST stay distinguishable by the
# caller: "absent" (consumer predates XACA-1261) and "unparseable" (a
# corrupted file on a consumer that HAS taken XACA-1261) call for different
# human responses and must never share one message.
_xaca1268_load_manifest() {
  local manifest="${FRAMEWORK_DIR}/share/scripts/personas-manifest.json"
  _XACA1268_MANIFEST_ROWS=()
  _XACA1268_MANIFEST_STATE="ok"

  if [ ! -f "$manifest" ]; then
    _XACA1268_MANIFEST_STATE="absent"
    return 0
  fi

  local out="" line
  if command -v jq >/dev/null 2>&1; then
    if ! jq -e '(type == "object") and (.deployments // [] | type == "array")' "$manifest" >/dev/null 2>&1; then
      _XACA1268_MANIFEST_STATE="unparseable"
      return 0
    fi
    out="$(jq -r '
      .deployments[]? | select((.team // "") != "")
      | "\(.team)\t\((.groups // []) | map(select(type == "string")) | join(" "))"
    ' "$manifest" 2>/dev/null)" || true
  elif command -v python3 >/dev/null 2>&1; then
    out="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null
import json, sys

try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
    deployments = data.get("deployments", []) if isinstance(data, dict) else None
    if not isinstance(deployments, list):
        raise ValueError("no deployments array")
except Exception:
    print("XACA1268-PARSE-ERROR")
    sys.exit(0)

for d in deployments:
    if not isinstance(d, dict):
        continue
    team = d.get("team")
    if not team or not isinstance(team, str):
        continue
    groups = d.get("groups") or []
    groups = [g for g in groups if isinstance(g, str)]
    print("%s\t%s" % (team, " ".join(groups)))
PYEOF
)"
    if [ "$out" = "XACA1268-PARSE-ERROR" ]; then
      _XACA1268_MANIFEST_STATE="unparseable"
      return 0
    fi
  else
    _XACA1268_MANIFEST_STATE="no-json-tool"
    return 0
  fi

  while IFS= read -r line; do
    if [ -n "$line" ]; then
      _XACA1268_MANIFEST_ROWS+=("$line")
    fi
  done <<< "$out"
  return 0
}

# Load ${AITEAMFORGE_CONFIG:-$HOME/.aiteamforge/team-paths.json} — same file
# and same env-var override convention as the existing XACA-0862 Source (c)
# read above (search this file for "_tp_reg_file") — into a flat
# "<slug>\t<working_dir-raw>\t<kanban_dir-raw>" row list. Raw (unexpanded)
# values only; expansion happens per-row via _xaca1268_expand_path() at the
# point of use.
#
# Sets (never unset on any path):
#   _XACA1268_REGISTRY_STATE  — ok | absent | unparseable | no-json-tool
#   _XACA1268_REGISTRY_ROWS   — array of "<slug>\t<working_dir>\t<kanban_dir>"
_xaca1268_load_registry() {
  local reg="${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}"
  _XACA1268_REGISTRY_ROWS=()
  _XACA1268_REGISTRY_STATE="ok"

  if [ ! -f "$reg" ]; then
    _XACA1268_REGISTRY_STATE="absent"
    return 0
  fi

  local out="" line
  if command -v jq >/dev/null 2>&1; then
    if ! jq -e '(type == "object") and (.teams // {} | type == "object")' "$reg" >/dev/null 2>&1; then
      _XACA1268_REGISTRY_STATE="unparseable"
      return 0
    fi
    out="$(jq -r '
      (.teams // {}) | to_entries[]? | select(.value | type == "object")
      | "\(.key)\t\(.value.working_dir // "")\t\(.value.kanban_dir // "")"
    ' "$reg" 2>/dev/null)" || true
  elif command -v python3 >/dev/null 2>&1; then
    out="$(python3 - "$reg" <<'PYEOF' 2>/dev/null
import json, sys

try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
    teams = data.get("teams", {}) if isinstance(data, dict) else None
    if not isinstance(teams, dict):
        raise ValueError("no teams object")
except Exception:
    print("XACA1268-PARSE-ERROR")
    sys.exit(0)

for slug, entry in teams.items():
    if not isinstance(entry, dict):
        continue
    wd = entry.get("working_dir") or ""
    kd = entry.get("kanban_dir") or ""
    if not isinstance(wd, str):
        wd = ""
    if not isinstance(kd, str):
        kd = ""
    print("%s\t%s\t%s" % (slug, wd, kd))
PYEOF
)"
    if [ "$out" = "XACA1268-PARSE-ERROR" ]; then
      _XACA1268_REGISTRY_STATE="unparseable"
      return 0
    fi
  else
    _XACA1268_REGISTRY_STATE="no-json-tool"
    return 0
  fi

  while IFS= read -r line; do
    if [ -n "$line" ]; then
      _XACA1268_REGISTRY_ROWS+=("$line")
    fi
  done <<< "$out"
  return 0
}

# The XACA-1268 hosted-group predicate itself. Populates
# _XACA1268_HOSTED_GROUPS with every persona GROUP name some shipped
# consumer on THIS machine will actually read — NEVER a team id, and NEVER
# derived by string surgery on one (-002 rejects option B for exactly that
# reason: get_template_id() covers only finance/legal/medical and would
# silently mishandle every freelance-* instance and the shared `mainevent`
# group, which belongs to no team at all).
#
# Emits print_warning/print_info per the fail-closed matrix for every
# degraded-input case. "The union is legitimately empty" and "the union
# could not be computed" must never collapse into the same silent outcome —
# see the STATE case blocks below and the caller's own success/failure
# reporting in update_team_personas().
#
# Sets (always, on every return path):
#   _XACA1268_HOSTED_GROUPS  — array of group ids to create/refresh
#   _XACA1268_INDETERMINATE — count of registry entries that could not be
#                              classified hosted/not-hosted (never treated
#                              as "not hosted")
# Always returns 0 — safe to call as a bare statement under `set -eo pipefail`.
_xaca1268_hosted_groups() {
  _XACA1268_HOSTED_GROUPS=()
  _XACA1268_INDETERMINATE=0

  local confs_dir="${FRAMEWORK_DIR}/share/teams"
  local reg_path="${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}"

  _xaca1268_load_manifest
  _xaca1268_load_registry

  case "$_XACA1268_MANIFEST_STATE" in
    absent)
      print_warning "XACA-1268: ${FRAMEWORK_DIR}/share/scripts/personas-manifest.json not found (this Cellar predates XACA-1261) — manifest-driven group-source creation (Rail 1) is OFF for this run; Rail 2 and the existing refresh path above are unaffected."
      ;;
    unparseable)
      print_warning "XACA-1268: ${FRAMEWORK_DIR}/share/scripts/personas-manifest.json exists but does not parse as JSON — manifest-driven group-source creation (Rail 1) is OFF for this run; Rail 2 and the existing refresh path above are unaffected."
      ;;
    no-json-tool)
      print_warning "XACA-1268: neither jq nor python3 is available — cannot read personas-manifest.json or ${reg_path}; group-source creation (both rails) is OFF for this run. The existing refresh path above is unaffected."
      ;;
  esac

  case "$_XACA1268_REGISTRY_STATE" in
    absent)
      print_warning "XACA-1268: registry ${reg_path} not found — group-source creation (both rails, registry-anchored) is OFF for this run. The existing config/deployed-target refresh path above is unaffected."
      return 0
      ;;
    unparseable)
      print_warning "XACA-1268: registry ${reg_path} exists but does not parse as JSON — group-source creation (both rails, registry-anchored) is OFF for this run. The existing config/deployed-target refresh path above is unaffected."
      return 0
      ;;
    no-json-tool)
      # Shared root cause already warned above (neither jq nor python3) —
      # both rails are registry-anchored too, so there is nothing further to
      # attempt.
      return 0
      ;;
  esac

  if [ ! -d "$confs_dir" ]; then
    print_warning "XACA-1268: ${confs_dir} not found — cannot resolve registry team ids against shipped team confs; group-source creation (both rails) is OFF for this run."
    return 0
  fi

  local rail1_ok=true
  if [ "$_XACA1268_MANIFEST_STATE" != "ok" ]; then
    rail1_ok=false
  fi

  # All loop-body locals declared up front, before any loop — a `local x=v`
  # INSIDE a loop body prints to stdout on the 2nd+ iteration under zsh (see
  # _xaca1268_has_git_root's comment / _resolve_git_roots precedent).
  local row slug wd_raw kd_raw wd kd wd_state kd_state
  local mrow mt mg mteam mgroups found_exact best tteam g u already src_root
  local -a rail1_groups=() rail2_groups=() union=()

  for row in "${_XACA1268_REGISTRY_ROWS[@]:-}"; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r slug wd_raw kd_raw <<< "$row"
    [ -n "$slug" ] || continue

    wd="$(_xaca1268_expand_path "$wd_raw")"
    kd="$(_xaca1268_expand_path "$kd_raw")"
    wd_state="$(_xaca1268_dir_state "$wd")"
    kd_state="$(_xaca1268_dir_state "$kd")"

    if [ "$wd_state" = "unreadable" ] || [ "$kd_state" = "unreadable" ]; then
      print_warning "XACA-1268: [${slug}] working_dir and/or kanban_dir exists but is not readable/accessible (permission denied) — cannot determine whether this team is hosted here; skipping (indeterminate)"
      _XACA1268_INDETERMINATE=$((_XACA1268_INDETERMINATE + 1))
      continue
    fi

    # ---- Rail 1: kb-sync-personas consumer-mode read -------------------
    if [ "$rail1_ok" = true ] && [ "$wd_state" = "ok" ]; then
      if _xaca1268_has_git_root "$wd"; then
        mteam=""
        mgroups=""
        found_exact=false
        for mrow in "${_XACA1268_MANIFEST_ROWS[@]:-}"; do
          [ -n "$mrow" ] || continue
          IFS=$'\t' read -r mt mg <<< "$mrow"
          if [ "$mt" = "$slug" ]; then
            mteam="$mt"; mgroups="$mg"; found_exact=true
            break
          fi
        done
        if [ "$found_exact" = false ]; then
          best="$(_xaca1268_best_conf_team "$slug" "$confs_dir")"
          if [ -n "$best" ]; then
            for mrow in "${_XACA1268_MANIFEST_ROWS[@]:-}"; do
              [ -n "$mrow" ] || continue
              IFS=$'\t' read -r mt mg <<< "$mrow"
              if [ "$mt" = "$best" ]; then
                mteam="$mt"; mgroups="$mg"
                break
              fi
            done
          fi
        fi
        if [ -z "$mteam" ]; then
          print_warning "XACA-1268: [${slug}] hosted here (real git work tree at ${wd}) but matches no personas-manifest.json row and no share/teams conf — cannot determine its persona group(s); skipping (indeterminate)"
          _XACA1268_INDETERMINATE=$((_XACA1268_INDETERMINATE + 1))
        elif [ -z "$mgroups" ]; then
          print_warning "XACA-1268: [${slug}] manifest row '${mteam}' carries no groups[] — nothing to create for this team via Rail 1"
        else
          for g in $mgroups; do
            rail1_groups+=("$g")
          done
        fi
      fi
    fi

    # ---- Rail 2: upgrade's own deploy steps (XACA-0862-005/021 pair) ---
    if [ "$wd_state" = "ok" ] && [ "$kd_state" = "ok" ]; then
      tteam="$(_xaca1268_best_conf_team "$slug" "$confs_dir")"
      if [ -n "$tteam" ]; then
        rail2_groups+=("$tteam")
      fi
      # No match: this registry slug has no shipped team conf at all. Not
      # warned here — the existing connect-script call site already reports
      # this class via _xaca0862_020_is_known_scoped_out / "no team template
      # matches"; duplicating it here would be noise, not new information.
    fi
  done

  for g in "${rail1_groups[@]:-}" "${rail2_groups[@]:-}"; do
    [ -n "$g" ] || continue
    already=false
    for u in "${union[@]:-}"; do
      [ "$u" = "$g" ] && { already=true; break; }
    done
    [ "$already" = true ] || union+=("$g")
  done

  src_root="${FRAMEWORK_DIR}/share/personas"
  for g in "${union[@]:-}"; do
    # `"${union[@]:-}"` on a genuinely empty (but declared) array still
    # yields ONE empty-string word, per bash/zsh array-expansion semantics —
    # the same reason every OTHER loop in this function over a `:-`
    # fallback array guards with this exact line first. Without it, an
    # empty union prints a spurious "candidate group id '' contains
    # characters..." warning instead of silently doing nothing (caught by
    # a fixture with zero share/teams/*.conf files — see selftest).
    [ -n "$g" ] || continue
    if ! _xaca0925_valid_team_id "$g"; then
      print_warning "XACA-1268: candidate group id '${g}' contains characters outside [A-Za-z0-9_-] — skipping (path-safety guard)"
      continue
    fi
    if [ ! -d "${src_root}/${g}/agents" ]; then
      # Not shipped by this Cellar. The refresh helper would also no-op
      # with "No shipped personas for this team" if handed this id, so
      # filtering here (rather than there) keeps the assert-present pass
      # below from warning about something that was never supposed to exist.
      continue
    fi
    _XACA1268_HOSTED_GROUPS+=("$g")
  done
  return 0
}

# ---------------------------------------------------------------------------
# XACA-1918: prune the working-dir files a persona recast/rename RETIRED.
#
# update_team_personas() below never deletes a working-dir persona the Cellar no
# longer ships (it only counts it as an "orphan"): an unknown file may be the
# user's. So a recast's old files (XACA-1885 Keeley, XACA-1723 renames) stayed
# forever (M1Mini, 2026-11-19). The REVIEWED list share/config/
# retired-persona-files.tsv names exactly those files; this step removes ONLY
# them, backup first (~/aiteamforge-backups/retired-personas/<ts>/), one log line
# per file. Everything else is the lib's rpf_prune contract (path allow-list,
# shipped-name guard, symlink/outside-dir refusal, backup fail-closed, --dry-run).
# Runs BEFORE update_team_personas so its orphan count reflects the prune.
# Fail-soft like the persona steps: it never aborts the upgrade.
# ---------------------------------------------------------------------------
prune_retired_persona_files() {
  print_section "Pruning Retired Persona Files"
  if [ "$_UPGRADE_RETIRED_PERSONA_LIB_OK" != true ] || ! declare -F rpf_prune >/dev/null 2>&1; then
    print_info "retired-persona-files.sh not shipped in this release — skipping (XACA-1918)"
    return 0
  fi
  local rc=0
  rpf_prune "${FRAMEWORK_DIR}/share/config/retired-persona-files.tsv" \
            "$WORKING_DIR" "${FRAMEWORK_DIR}/share" \
            "${HOME}/aiteamforge-backups/retired-personas" "$DRY_RUN" || rc=$?
  # One summary line, always (R5): skipped = kept because still shipped + refused.
  local _skipped=$(( ${RPF_KEPT_SHIPPED:-0} + ${RPF_REFUSED:-0} ))
  if [ "$rc" -ne 0 ]; then
    print_warning "Retired persona files: pruned ${RPF_PRUNED:-0}, skipped ${_skipped}, failed ${RPF_FAILED:-0} — did not complete (rc ${rc}), continuing; see 'aiteamforge doctor --check persona-orphans'"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Retired persona files (dry run): would prune ${RPF_PLANNED:-0}, skipped ${_skipped}, failed 0"
  else
    print_success "Retired persona files: pruned ${RPF_PRUNED:-0}, skipped ${_skipped}, failed ${RPF_FAILED:-0}"
  fi
  return 0
}

update_team_personas() {
  print_section "Updating Team Personas"

  local _XACA0925_PERSONAS_SOURCE_ROOT="${FRAMEWORK_DIR}/share/personas"
  if [ ! -d "$_XACA0925_PERSONAS_SOURCE_ROOT" ]; then
    print_warning "Framework share/personas not found — skipping persona refresh"
    return 0
  fi

  # get_configured_teams (config.sh) can `return 1` under set -e when
  # .aiteamforge-config is missing/unreadable; `|| true` matches the house
  # convention at aiteamforge-start.sh:364 / aiteamforge-doctor.sh:805.
  local teams_str=""
  teams_str=$(get_configured_teams 2>/dev/null) || true

  local -a teams=()
  if [ -n "$teams_str" ]; then
    read -ra teams <<< "$teams_str"
  fi

  # XACA-0931: `.teams[]` alone makes this refresh a proven no-op on a box
  # whose config is stale/incomplete — measured on darren-m4-mini,
  # `.teams[]` == ["finance"] while legal+medical personas are demonstrably
  # deployed and in active use (XACA-0931 field evidence §4). Extend the
  # enumeration to the UNION of configured teams and every team that already
  # has an on-disk nested-project deploy target (pt_enumerate_targets,
  # lib/persona-targets.sh) — a deployed persona dir is conclusive evidence
  # the team is installed, independent of what the config says
  # (XACA-0931-001 §2.4/§3.4).
  #
  # XACA-1268 UPDATE — the comment this replaces asserted "upgrade never
  # MATERIALISES a new team" as a structural guarantee of this union. That
  # claim was already false by the time XACA-1268 was filed:
  # update_mandatory_teams() runs eleven lines above this function in the
  # call sequence below (search this file for "update_mandatory_teams") and
  # deliberately backfills a WHOLE team onto machines that never had it,
  # gated on a shipped `"mandatory": true` registry key — that is
  # `update_mandatory_teams`' own job (see its header comment), not an
  # accident this comment failed to anticipate. The live rule, accurate as
  # of XACA-1268, is narrower and additive, not structural-by-omission:
  #
  #   Upgrade never materializes a TEAM (no board, no kanban_dir, no
  #   registry entry, no connect/startup scripts, no LaunchAgent — none of
  #   that machinery is produced here). It DOES materialize a persona GROUP
  #   SOURCE directory (${WORKING_DIR}/<group>/personas/agents — just the
  #   handful of .md files under it) when, and only when, a shipped
  #   consumer on THIS machine will actually read it. See
  #   _xaca1268_hosted_groups() above and
  #   kanban/plans/XACA-1268/XACA-1268-002-create-semantics-decision.md
  #   (binding) for the full derivation of that predicate.
  #
  # This is the THIRD scoped exception carved into this same file's
  # "upgrade is refresh-only" convention, and it is the narrowest of the
  # three — a group is not a team (12 shipped groups, 11 shipped teams;
  # `mainevent` belongs to no team at all), so nothing this exception
  # creates ever grows into team-shaped machinery on its own:
  #   XACA-0771 — materializes a missing shared alias FILE, gated on
  #               membership in an explicit mandatory-basename set.
  #   XACA-1070 — materializes a whole TEAM, gated on `"mandatory": true`
  #               in shipped registry data (update_mandatory_teams, above).
  #   XACA-1268 — materializes a persona GROUP SOURCE dir, gated on the
  #               reading consumer's OWN hosted predicate (this comment).
  # A prior version of this comment described present-state behaviour as
  # though it were an invariant of the code, and it silently stopped being
  # true the moment XACA-1070 shipped — leave an accurate rule here instead
  # of repeating that mistake for whoever reads this next.
  #
  # ORDERING: this function runs BEFORE deploy_team_personas_to_projects in
  # the run sequence (see the call site below update_team_personas). That is
  # a correctness requirement, not a preference — deploying stale SOURCE over
  # a currently-correct DEPLOYED copy is an active regression, not a no-op.
  # Measured on darren-m4-mini's `medical` target: deployed content already
  # matched the Cellar while working-dir source did not (XACA-0931 field
  # evidence §3) — pushing source -> deployed there, before refreshing
  # source from the Cellar, would have overwritten current content with
  # stale content.
  _xaca0931_load_persona_targets
  if [ "${_XACA0931_TARGETS_UNINSPECTABLE:-0}" -gt 0 ]; then
    print_warning "Could not fully determine deployed persona targets (${_XACA0931_TARGETS_UNINSPECTABLE} uninspectable) — the .teams[] union below may be incomplete; see warnings above"
  fi

  local -a _xaca0931_discovered_teams=()
  local _pt_line _pt_team _pt_dir _already_known _known
  for _pt_line in "${_XACA0931_TARGETS[@]:-}"; do
    [ -n "$_pt_line" ] || continue
    IFS=$'\t' read -r _pt_team _pt_dir <<< "$_pt_line"
    [ -n "$_pt_team" ] || continue
    _already_known=false
    for _known in "${_xaca0931_discovered_teams[@]:-}"; do
      [ "$_known" = "$_pt_team" ] && { _already_known=true; break; }
    done
    [ "$_already_known" = true ] || _xaca0931_discovered_teams+=("$_pt_team")
  done

  local _dt _ct _team_in_configured _dest_precheck
  for _dt in "${_xaca0931_discovered_teams[@]:-}"; do
    [ -n "$_dt" ] || continue
    _team_in_configured=false
    for _ct in "${teams[@]:-}"; do
      [ "$_ct" = "$_dt" ] && { _team_in_configured=true; break; }
    done
    if [ "$_team_in_configured" = false ]; then
      _dest_precheck="${WORKING_DIR}/${_dt}/personas/agents"
      if [ ! -d "$_dest_precheck" ]; then
        # XACA-0931-001 §3.4 (branch ii): a deployed target exists for this
        # team but its working-dir SOURCE never has. Repairing it from the
        # Cellar is a first-time REPAIR, not a routine refresh — log it as
        # such rather than folding it silently into the loop below.
        # (_xaca0925_refresh_team_personas creates $_dest_precheck fresh from
        # the Cellar when it does not yet exist — no special-casing needed
        # beyond including this team in the loop.)
        print_warning "[${_dt}] SOURCE persona dir ${_dest_precheck} does not exist yet, but this team has a deployed (.claude/agents) target on disk — repairing from the Cellar. '${_dt}' is missing from .aiteamforge-config .teams[]; that config is incomplete."
      else
        print_warning "[${_dt}] deployed persona target(s) found on disk but '${_dt}' is not listed in .aiteamforge-config .teams[] — refreshing its SOURCE anyway; the config is incomplete."
      fi
      teams+=("$_dt")
    fi
  done

  # XACA-1268: extend the enumeration a SECOND time with GROUP sources a
  # shipped consumer on this machine will actually read but this box was
  # never `install-team.sh`-provisioned for (see -002, binding). This
  # appends a persona GROUP id to the SAME `teams` array the loop below
  # already refreshes via the EXISTING _xaca0925_refresh_team_personas() —
  # no new create path, see the rewritten comment above this function's
  # `_xaca0931_load_persona_targets` call.
  _xaca1268_hosted_groups
  if [ "${_XACA1268_INDETERMINATE:-0}" -gt 0 ]; then
    # `if`, not an embedded `cond && a || b` ternary — set -eo pipefail
    # abort risk aside (see _xaca1268_hosted_groups' own comment on that
    # class of hazard), plain `if` reads unambiguously either way.
    local _xaca1268_entry_word="entries"
    if [ "${_XACA1268_INDETERMINATE}" -eq 1 ]; then
      _xaca1268_entry_word="entry"
    fi
    print_warning "XACA-1268: ${_XACA1268_INDETERMINATE} registry ${_xaca1268_entry_word} could not be classified as hosted/not-hosted here — see warnings above for detail; never treated as 'not hosted'."
  fi

  local _hg _hg_already _hg_known
  local -a _xaca1268_new_groups=()
  for _hg in "${_XACA1268_HOSTED_GROUPS[@]:-}"; do
    [ -n "$_hg" ] || continue
    _hg_already=false
    for _hg_known in "${teams[@]:-}"; do
      [ "$_hg_known" = "$_hg" ] && { _hg_already=true; break; }
    done
    if [ "$_hg_already" = false ]; then
      teams+=("$_hg")
      _xaca1268_new_groups+=("$_hg")
    fi
  done

  if [ ${#_xaca1268_new_groups[@]} -gt 0 ]; then
    print_info "XACA-1268: creating persona source(s) for group(s) hosted here but never provisioned: ${_xaca1268_new_groups[*]}"
  elif [ "$_XACA1268_REGISTRY_STATE" = "ok" ] && [ "$_XACA1268_MANIFEST_STATE" = "ok" ]; then
    # Fail-closed matrix row 13: an empty result and a computation that
    # never ran must never look the same. Both authority sources (the
    # manifest and the registry) read cleanly this run and still produced
    # no missing group — say so explicitly rather than printing nothing,
    # which would be indistinguishable from this step never having run.
    print_success "XACA-1268: hosted-group check clean — personas-manifest.json and ${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json} both read successfully; no missing group source found"
  fi

  if [ ${#teams[@]} -eq 0 ]; then
    print_warning "No configured or discovered teams found — skipping persona refresh"
    return 0
  fi

  local total_updated=0
  local team

  for team in "${teams[@]}"; do
    # XACA-0925-013/015: this branch is now LIVE — the helper can return 1
    # (failed backup, failed mkdir, or any failed per-file cp). One team's
    # failure must not abort the unattended nightly upgrade, so we warn and
    # move on to the next team rather than returning/exiting. Do NOT `continue`
    # here: _XACA0925_TEAM_UPDATED already reflects the true (possibly
    # partial) write count set by the helper regardless of its return value,
    # so folding it into total_updated on both paths keeps the end-of-run
    # total honest instead of hiding partial writes from a failed team.
    if ! _xaca0925_refresh_team_personas "$team"; then
      print_warning "[${team}] Persona refresh did not complete cleanly — continuing with remaining teams (fail-soft; see warning above for detail)"
    fi
    total_updated=$((total_updated + _XACA0925_TEAM_UPDATED))
    if [ "${_XACA0925_TEAM_ORPHANS:-0}" -gt 0 ]; then
      print_warning "[${team}] ${_XACA0925_TEAM_ORPHANS} orphan persona file(s) in working dir with no Cellar counterpart (left in place, not deleted)"
    fi
  done

  # XACA-1268 assert-present pass (XACA-0771 house pattern): after acting,
  # loudly warn — never hard-fail — on any group this run expected to
  # materialize but didn't (e.g. the per-file cp loop above hit a write
  # failure for every file). Skipped under --dry-run: nothing was actually
  # written this run, so there is nothing to verify.
  if [ "$DRY_RUN" != true ]; then
    local _xaca1268_ap_group
    for _xaca1268_ap_group in "${_xaca1268_new_groups[@]:-}"; do
      [ -n "$_xaca1268_ap_group" ] || continue
      if [ ! -d "${WORKING_DIR}/${_xaca1268_ap_group}/personas/agents" ]; then
        print_warning "XACA-1268: [${_xaca1268_ap_group}] expected to materialize this run but ${WORKING_DIR}/${_xaca1268_ap_group}/personas/agents still does not exist — see this team's refresh warning above for the cause"
      fi
    done
  fi

  if [ $total_updated -eq 0 ]; then
    print_success "All team personas up to date"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would update ${total_updated} persona file(s) across configured teams"
  else
    print_success "Updated ${total_updated} persona file(s) across configured teams"
  fi
}

# ---------------------------------------------------------------------------
# deploy_team_personas_to_projects
#
# XACA-0931-002: closes the loop the parent ticket is named for. Upgrade
# refreshed the SOURCE just above (update_team_personas) — this pushes that
# content out to every already-deployed nested-project target on this box
# (S2 -> S3, XACA-0931-001's vocabulary). Restores, on the unattended
# upgrade path, the self-healing behaviour a team-session start was assumed
# (wrongly, on the tap-consumer branch — see the deploy_team_personas
# --force fix in scripts/lcars-launch-helpers.sh, same ticket, separate
# commit) to already provide.
#
# NAMED deploy_team_personas_to_projects, deliberately NOT deploy_team_personas
# (XACA-0931-001 §3.5): that name belongs to a function in
# scripts/lcars-launch-helpers.sh — canonical in dev-team AND mirrored into
# homebrew-tap/share/scripts/. This file is tap-native with no dev-team
# canonical; sharing a name with a mirrored helper is a collision waiting to
# happen the moment anything sources both into one process.
#
# Invokes deploy-worktree-personas.sh directly, as a SUBPROCESS, rather than
# routing through deploy_team_personas, for five reasons (full detail in
# XACA-0931-001 §3.5): (1) dependency direction — a tap-native upgrade must
# not depend on a mirrored file's freshness to do its job; (2)
# deploy_team_personas branches on kb-sync-personas presence, a dev-machine
# concept meaningless during a tap upgrade; (3) it swallows all output and
# cannot report per-target counts; (4) it passes no --force, so against an
# already-deployed target it is a marker no-op (see the field evidence's §5 —
# `.synced-from-tap` present is a permanent skip without --force); (5)
# update_aux_scripts (earlier in this run) already owns
# ${WORKING_DIR}/scripts/deploy-worktree-personas.sh, so this dependency is
# already tap-internal and already current by the time this runs.
#
# --force is safe unconditionally here: deployed persona files are ephemeral
# synced copies kept untracked via the target repo's .git/info/exclude
# (_deploy_nested_main_root writes that exclude itself) — an unconditional
# rewrite of a handful of small files per target is cheap and idempotent, and
# risks no user content.
#
# Failure semantics (XACA-0931-001 §3.7) — read before changing this
# function: a per-target failure is NON-FATAL (warn, count, continue); the
# step as a WHOLE never aborts the upgrade (matches update_team_personas'
# fail-soft convention); a summary line prints on every run, including a
# genuine "0 target(s)" run; "no targets" and "could not determine targets"
# are never allowed to collapse into the same signal; and F>0/U>0 survive to
# the end-of-run summary via UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS, without
# changing the upgrade's exit status.
# ---------------------------------------------------------------------------
deploy_team_personas_to_projects() {
  print_section "Deploying Personas to Project Directories"

  local deployer="${WORKING_DIR}/scripts/deploy-worktree-personas.sh"
  if [ ! -f "$deployer" ]; then
    print_warning "deploy-worktree-personas.sh not found at ${deployer} (expected to already be refreshed by update_aux_scripts earlier in this run) — skipping deploy-to-projects step"
    UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS=true
    UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY="deployer script missing at ${deployer}"
    return 0
  fi

  # .teams[] cross-check state (XACA-0931-001 §3.3) — informational only,
  # never a gate. Distinguish "config says no teams" from "config could not
  # be read at all": the latter must not silently suppress every cross-check
  # warning below (a missing/unreadable config is itself notable, not a
  # reason to go quiet).
  local teams_str=""
  teams_str=$(get_configured_teams 2>/dev/null) || true
  local -a configured_teams=()
  if [ -n "$teams_str" ]; then
    read -ra configured_teams <<< "$teams_str"
  fi
  local configured_lookup_failed=false
  if [ ! -f "$(get_config_file)" ]; then
    configured_lookup_failed=true
    print_warning "Could not read .aiteamforge-config — the .teams[] cross-check below is skipped for all targets (config missing/unreadable, not necessarily empty)"
  fi

  # SECOND enumeration of the run, deliberately NOT a cached reuse of the one
  # in update_team_personas (~line 2872). update_team_personas can CREATE a
  # persona source dir between the two calls, so a cached result would be a
  # pre-repair view of the filesystem used to decide what to overwrite. Full
  # rationale on the function's own doc comment (~line 2775).
  _xaca0931_load_persona_targets
  local target_uninspectable="${_XACA0931_TARGETS_UNINSPECTABLE:-0}"

  local -a dry_run_args=()
  [ "$DRY_RUN" = true ] && dry_run_args=(--dry-run)

  local refreshed=0 skipped=0 failed=0
  local any_target=false
  local line team project_dir mode in_configured ct deploy_rc

  for line in "${_XACA0931_TARGETS[@]:-}"; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r team project_dir mode <<< "$line"
    [ -n "$team" ] && [ -n "$project_dir" ] || continue
    mode="${mode:-git}"   # XACA-1305: missing 3rd column -> git (backward compat)
    any_target=true

    # Defense-in-depth path-safety guard (matches _xaca0925_valid_team_id) —
    # team ids here come from tap-shipped share/teams/*.conf basenames, not
    # arbitrary user config, so this should never fire in practice; kept for
    # the same reason the SOURCE-refresh path keeps it.
    if ! _xaca0925_valid_team_id "$team"; then
      print_warning "[${team}] Team id contains characters outside [A-Za-z0-9_-] — skipping deploy for ${project_dir} (path-safety guard)"
      skipped=$((skipped + 1))
      continue
    fi

    # .teams[] cross-check (XACA-0931-001 §3.3): refresh anyway either way —
    # a deployed persona dir on disk is conclusive evidence the team is
    # installed, regardless of what the config says. This only decides
    # whether to also surface a warning that the config itself is incomplete.
    if [ "$configured_lookup_failed" = false ]; then
      in_configured=false
      for ct in "${configured_teams[@]:-}"; do
        [ "$ct" = "$team" ] && { in_configured=true; break; }
      done
      if [ "$in_configured" = false ]; then
        print_warning "[${team}] deployed personas found at ${project_dir} but '${team}' is not listed in .aiteamforge-config .teams[] — refreshing anyway; the config is incomplete. Its SOURCE was already refreshed earlier this run (update_team_personas unions .teams[] with on-disk deploy targets), so this deploy is publishing current content, not stale content."
      fi
    fi

    deploy_rc=0
    # XACA-1305: route by the enumerator's OWN mode column — this is the one
    # place git-ness was decided (persona-targets.sh); never re-derive it
    # here (k501 sibling-heuristic drift).
    if [ "$mode" = "flat" ]; then
      "$deployer" --flat-dir "$project_dir" "$team" --force "${dry_run_args[@]}" || deploy_rc=$?
    else
      "$deployer" --nested-main-root "$project_dir" "$team" --force "${dry_run_args[@]}" || deploy_rc=$?
    fi
    if [ "$deploy_rc" -eq 0 ]; then
      refreshed=$((refreshed + 1))
    else
      failed=$((failed + 1))
      case "$deploy_rc" in
        3)
          print_warning "[${team}] Deploy to ${project_dir} failed (exit 3: no persona source found — see deploy-worktree-personas.sh's exit-code table) — continuing with remaining targets (fail-soft)"
          ;;
        4)
          print_warning "[${team}] Deploy to ${project_dir} failed (exit 4: target is inside a git work tree, refused by --flat-dir — mode/target mismatch) — continuing with remaining targets (fail-soft)"
          ;;
        *)
          print_warning "[${team}] Deploy to ${project_dir} failed (exit ${deploy_rc}) — continuing with remaining targets (fail-soft)"
          ;;
      esac
    fi
  done

  local summary="Deployed personas: ${refreshed} target(s) refreshed, ${skipped} skipped, ${failed} failed, ${target_uninspectable} uninspectable"

  # "No targets" and "could not determine targets" must never collapse into
  # the same signal (XACA-0931-001 §3.7 point 4 — a live near-miss during
  # this ticket's own field probe: a non-login-shell PATH artifact made
  # `brew: NONE` / `teams: <empty>` read exactly like the benign case).
  if [ "$any_target" = false ]; then
    if [ "$target_uninspectable" -gt 0 ]; then
      print_warning "Could not determine persona deploy targets (${target_uninspectable} uninspectable) — see warnings above"
    else
      print_info "No nested-project persona deploy targets found on this box"
    fi
  fi

  # A run that finds nothing prints "0 target(s)" rather than nothing —
  # absence of output must never be indistinguishable from success.
  if [ "$failed" -eq 0 ] && [ "$target_uninspectable" -eq 0 ]; then
    print_success "$summary"
  else
    print_warning "$summary"
    UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS=true
    UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY="$summary"
  fi

  return 0
}

# ---------------------------------------------------------------------------
# _xaca1216_team_persona_deploy_mode <conf>
#
# XACA-1216: print a team conf's persona-deploy VERDICT.
# Same subshell-isolation contract as _connect_script_team_flags: the conf is
# sourced in a SUBSHELL so none of its assignments leak into the upgrade, and
# `set +eo pipefail` keeps a malformed conf from aborting it. Unlike that
# helper, a conf that fails to source is NOT collapsed into the benign default
# — it prints the sentinel "#UNREADABLE" so the caller can count it as
# uninspectable instead of silently treating a possibly-flagged team as
# unflagged. (Every shipped conf sources with rc 0, measured 2026-09-14.)
#
# Same verdict as install-team.sh and the startup template (XACA-1216-017):
#   ""                      TEAM_PERSONA_DEPLOY_MODE unset/empty — no deploy
#   flat-dir                flat-dir on a non-project team — deploy
#   #PROJECTS               flat-dir with TEAM_HAS_PROJECTS=true — no deploy
#                           (flat-dir targets a non-project team's single
#                           working dir)
#   #INVALID <%q value>     any other value — no deploy
#   #UNREADABLE             the conf failed to source
# ---------------------------------------------------------------------------
_xaca1216_team_persona_deploy_mode() {
  (
    set +eo pipefail
    TEAM_PERSONA_DEPLOY_MODE=""
    TEAM_HAS_PROJECTS=""
    # shellcheck disable=SC1090
    if ! . "$1" >/dev/null 2>&1; then
      printf '%s' '#UNREADABLE'
      exit 0
    fi
    case "${TEAM_PERSONA_DEPLOY_MODE:-}" in
      "") ;;
      flat-dir)
        if [ "${TEAM_HAS_PROJECTS:-}" = "true" ]; then
          printf '%s' '#PROJECTS'
        else
          printf '%s' 'flat-dir'
        fi
        ;;
      *) printf '#INVALID %q' "$TEAM_PERSONA_DEPLOY_MODE" ;;
    esac
  ) || printf '%s' '#UNREADABLE'
}

# ---------------------------------------------------------------------------
# deploy_flat_team_personas
#
# XACA-1216: the upgrade-path half of the flat-dir persona deploy. Teams whose
# conf sets TEAM_PERSONA_DEPLOY_MODE="flat-dir" (spacedock today) keep their
# crew in a working dir that is NOT a git work tree, which
# deploy_team_personas_to_projects (git project roots only) can never reach.
#
# WHY UPGRADE HAS TO DO THIS AT ALL: the rendered <team>-startup.sh deploys
# on every startup, but `aiteamforge upgrade` never regenerates that master
# startup script (update_templates renders only into config/). A host
# provisioned before XACA-1216 therefore has a startup with no deploy step,
# and this function is the only thing that reaches it.
#
# Contract:
#   • Sequenced IMMEDIATELY after deploy_team_personas_to_projects, i.e. after
#     update_team_personas has refreshed the S2 source. It must NOT move into
#     update_mandatory_teams: that runs before update_team_personas and would
#     publish the previous release's personas (XACA-0931-001 §3.6 regression).
#   • REFRESH-ONLY. A team is a target only when its S2 source
#     ${WORKING_DIR}/<team>/personas/agents already exists; this never
#     materializes a team, and never creates a working dir. The working dir is
#     the REGISTERED one (aiteamforge_team_working_dir — the resolver XACA-1070
#     uses), not re-derived from the conf.
#   • AITEAMFORGE_DIR is passed explicitly as $WORKING_DIR: kanban-helpers
#     resets it on dev machines, and the deployer reads its source from it.
#   • Counters: refreshed (deployer rc 0 AND --verify-flat-dir rc 0; under
#     --dry-run rc 0 alone, nothing was written to verify) / refused (deployer
#     rc 4 — target is inside a git work tree, left to the git-aware modes) /
#     failed (any other nonzero, OR rc 0 with a failed/absent verification) /
#     uninspectable (unreadable conf, invalid TEAM_PERSONA_DEPLOY_MODE value,
#     flat-dir on a TEAM_HAS_PROJECTS=true team, unresolvable or absent
#     working dir, resolver unavailable). Invalid/project-team verdicts warn
#     whether or not the team is provisioned here — they are conf defects. A summary line ALWAYS prints, including
#     "0 target(s)", so "nothing to do" is never indistinguishable from "did
#     not run".
#   • Fail-soft: never aborts the upgrade, never changes its exit status. Any
#     refusal/failure/uninspectable sets UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS
#     and APPENDS to UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY (the previous step
#     may already have written one — overwriting it would hide that warning).
#   • Honours --dry-run by forwarding --dry-run to the deployer.
# ---------------------------------------------------------------------------
deploy_flat_team_personas() {
  print_section "Deploying Personas to Flat Team Working Directories"

  local deployer="${WORKING_DIR}/scripts/deploy-worktree-personas.sh"
  local teams_dir="${FRAMEWORK_DIR}/share/teams"
  local -a dry_run_args=()
  [ "$DRY_RUN" = true ] && dry_run_args=(--dry-run)

  local targets=0 refreshed=0 refused=0 failed=0 uninspectable=0
  local conf team mode wd deploy_rc verify_rc verify_out

  if [ ! -d "$teams_dir" ]; then
    print_warning "Team conf directory not found at ${teams_dir} — cannot determine flat-dir persona deploy targets"
    uninspectable=$((uninspectable + 1))
  else
    for conf in "$teams_dir"/*.conf; do
      [ -f "$conf" ] || continue
      team="$(basename "$conf" .conf)"
      mode="$(_xaca1216_team_persona_deploy_mode "$conf")"
      case "$mode" in
        flat-dir) ;;
        '#UNREADABLE')
          print_warning "[${team}] ${conf} failed to source — cannot tell whether it is a flat-dir persona deploy team (uninspectable)"
          uninspectable=$((uninspectable + 1))
          continue
          ;;
        '#PROJECTS')
          print_warning "[${team}] ${conf} sets TEAM_PERSONA_DEPLOY_MODE=flat-dir on a project team (TEAM_HAS_PROJECTS=true) — flat-dir is for non-project teams only; not deploying (uninspectable)"
          uninspectable=$((uninspectable + 1))
          continue
          ;;
        '#INVALID '*)
          print_warning "[${team}] invalid TEAM_PERSONA_DEPLOY_MODE=${mode#\#INVALID } in ${conf} (allowed: flat-dir or empty) — treated as unset; no flat-dir persona deploy (uninspectable)"
          uninspectable=$((uninspectable + 1))
          continue
          ;;
        '') continue ;;
        *)
          # Unreachable by construction; fail visible rather than silent.
          print_warning "[${team}] unrecognised persona-deploy verdict for ${conf} — not deploying (uninspectable)"
          uninspectable=$((uninspectable + 1))
          continue
          ;;
      esac

      if ! _xaca0925_valid_team_id "$team"; then
        print_warning "[${team}] Team id contains characters outside [A-Za-z0-9_-] — skipping flat-dir persona deploy (path-safety guard)"
        uninspectable=$((uninspectable + 1))
        continue
      fi

      # Refresh-only: no S2 source on this box means the team is not
      # provisioned here. Not a target, not a warning.
      if [ ! -d "${WORKING_DIR}/${team}/personas/agents" ]; then
        print_info "[${team}] flat-dir persona deploy team not provisioned on this machine (no ${WORKING_DIR}/${team}/personas/agents) — nothing to refresh"
        continue
      fi
      targets=$((targets + 1))

      if ! command -v aiteamforge_team_working_dir >/dev/null 2>&1; then
        print_warning "[${team}] aiteamforge_team_working_dir() unavailable (aiteamforge-paths.sh not sourced) — cannot resolve the working dir to deploy into (uninspectable)"
        uninspectable=$((uninspectable + 1))
        continue
      fi
      wd="$(aiteamforge_team_working_dir "$team" 2>/dev/null)" || wd=""
      if [ -z "$wd" ]; then
        print_warning "[${team}] could not resolve a registered working dir — flat-dir persona deploy skipped (uninspectable)"
        uninspectable=$((uninspectable + 1))
        continue
      fi
      if [ ! -d "$wd" ]; then
        print_warning "[${team}] registered working dir ${wd} does not exist — flat-dir persona deploy skipped; upgrade never creates it (uninspectable)"
        uninspectable=$((uninspectable + 1))
        continue
      fi

      if [ ! -f "$deployer" ]; then
        print_warning "[${team}] deploy-worktree-personas.sh not found at ${deployer} (expected from update_aux_scripts earlier in this run) — flat-dir persona deploy failed"
        failed=$((failed + 1))
        continue
      fi

      deploy_rc=0
      AITEAMFORGE_DIR="$WORKING_DIR" "$deployer" --flat-dir "$wd" "$team" --force "${dry_run_args[@]}" || deploy_rc=$?
      case "$deploy_rc" in
        0)
          # rc 0 is the deployer's word, not evidence (XACA-1216-018): a no-op
          # or stubbed deploy exits 0 having written nothing, and files left by
          # an older deploy would pass a presence test. "refreshed" needs
          # --verify-flat-dir exit 0 as well — the ONE content-level evidence
          # check shared with install-team.sh and the startup "Personas" row
          # (it recomputes expected bytes from the source, never reads the
          # marker). A verifier that errors or is absent is a FAILURE. Skipped
          # under --dry-run: a dry run writes nothing, so there is nothing to
          # verify and a verify FAIL would be noise, not a finding.
          if [ "$DRY_RUN" = true ]; then
            refreshed=$((refreshed + 1))
          else
            verify_rc=0
            verify_out="$(AITEAMFORGE_DIR="$WORKING_DIR" "$deployer" --verify-flat-dir "$wd" "$team" 2>&1)" || verify_rc=$?
            if [ "$verify_rc" -eq 0 ]; then
              refreshed=$((refreshed + 1))
            else
              failed=$((failed + 1))
              print_warning "[${team}] Deploy into ${wd} exited 0 but content verification FAILED (verify exit ${verify_rc}): $(printf '%s' "$verify_out" | tr '\n' ';' | sed 's/;/; /g') — counted failed (fail-soft)"
            fi
          fi
          ;;
        4)
          refused=$((refused + 1))
          print_warning "[${team}] Deploy into ${wd} REFUSED (exit 4): the working dir is inside a git work tree — left to the git-aware deploy modes; this team's crew has no flat-dir personas here"
          ;;
        *)
          failed=$((failed + 1))
          print_warning "[${team}] Deploy into ${wd} failed (exit ${deploy_rc}) — continuing (fail-soft)"
          ;;
      esac
    done
  fi

  local summary_prefix="Flat-dir persona deploy"
  [ "$DRY_RUN" = true ] && summary_prefix="Flat-dir persona deploy (dry run)"
  local summary="${summary_prefix}: ${targets} target(s): ${refreshed} refreshed, ${refused} refused, ${failed} failed, ${uninspectable} uninspectable"

  if [ "$targets" -eq 0 ] && [ "$uninspectable" -eq 0 ]; then
    print_info "No provisioned flat-dir persona deploy teams on this box"
  fi

  if [ "$refused" -eq 0 ] && [ "$failed" -eq 0 ] && [ "$uninspectable" -eq 0 ]; then
    print_success "$summary"
  else
    print_warning "$summary"
    UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS=true
    if [ -n "$UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY" ]; then
      UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY="${UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY}; ${summary}"
    else
      UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY="$summary"
    fi
  fi

  return 0
}

# ---------------------------------------------------------------------------
# update_team_image_assets
#
# XACA-1221 (subitem 004): refresh team logos/avatars on an ALREADY-PROVISIONED
# machine. Two gaps left these assets stuck at whatever a team's fresh
# `aiteamforge setup` happened to ship:
#   • install-team.sh copies avatars (`share/personas/<t>/avatars`) but never
#     logos (`share/terminals/<t>/logos`) — logos have never had ANY upgrade
#     path, ever.
#   • aiteamforge-setup.sh copies both, but ONLY on a fresh install. A team
#     provisioned before its avatar/logo PNGs existed in the tap — e.g. Space
#     Dock, backfilled on M4Mini 0.20.11 before XACA-1212 added its avatars
#     and logos — never receives them, and any team
#     whose PNGs are later updated in a tap release never sees the update
#     either. `aiteamforge upgrade` is the only step that runs on every
#     already-provisioned box, so it is the only place this can be fixed.
#
# Targets: the union of team ids that ship `share/personas/<t>/avatars/*.png`
# or `share/terminals/<t>/logos/*.png` in THIS release, filtered to teams that
# pass `_xaca0925_valid_team_id` (path-safety) AND already have a
# `${WORKING_DIR}/<t>` dir. REFRESH-ONLY — a team dir that does not exist yet
# is never created here (that is `update_mandatory_teams`' job, which runs
# earlier in the sequence so a freshly-backfilled team's dir exists by the
# time this runs). `.aiteamforge-config`'s `.teams` list is deliberately NOT
# used as the filter — measured stale on M4Mini (XACA-0931 finding, still
# true here) while 9 team dirs on that box hold setup-delivered assets.
#
# Mirrors aiteamforge-setup.sh's two destinations per asset: the per-team dir
# (`<t>/personas/avatars` or `<t>/terminals/logos`, read by LCARS `serve_image`)
# AND the flat `${WORKING_DIR}/avatars/` pool (read by agent-panel-display.sh).
#
# Semantics:
#   • Per shipped `*.png`: `cmp -s` against the destination copy. Identical ->
#     "current". Missing or different -> `cp` over it ("written"). NEVER
#     deletes an extra file a user may have added — globs are `*.png` only
#     (so `originals/` subdirs and non-PNG files are untouched) and every glob
#     iteration uses `[ -f ] || continue`, never a bare `cp <glob>` (the
#     XACA-1212 errexit-abort class: a glob matching nothing left unquoted in
#     a `cp` argument list aborts the whole upgrade under this script's
#     `set -eo pipefail`, silently, because stderr is discarded at the call
#     site — see aiteamforge-setup.sh's own XACA-1212 comment above its
#     avatar/logo loop).
#   • --dry-run: still does the `cmp` and counts what WOULD be written, but no
#     `mkdir`/`cp` runs; the summary line gets a "(dry run)" suffix.
#   • Fail-soft: a per-file `mkdir -p`/`cp` failure increments `failed`,
#     prints a `print_warning`, and the loop continues to the next file/team.
#     This function ALWAYS returns 0 and ALWAYS prints its summary line
#     (including the "0 target(s)" case) — same house convention as
#     `deploy_flat_team_personas` above, so "nothing to refresh" is never
#     indistinguishable from "did not run". It deliberately does NOT touch
#     `UPGRADE_PERSONA_DEPLOY_*` — those globals belong to the persona-deploy
#     family of steps; these assets are cosmetic and their own warnings would
#     otherwise get folded into an unrelated section's summary.
#   • Every glob-derived loop variable is guarded with `[ -f "$f" ] || continue`
#     before use, so a team that ships a `logos/` or `avatars/` dir with zero
#     PNGs (or none at all — the outer per-`kind` `[ -d "$src" ] || continue`
#     handles that) cannot abort the run under `set -eo pipefail`, matching
#     the fix aiteamforge-setup.sh already applies at its own copy loop.
#
# Canonical-source note: this file (aiteamforge-upgrade.sh) is tap-native —
# edit it here in the submodule and push the inner commit directly; there is
# no dev-team canonical copy to keep in sync (unlike lcars-ui/server.py,
# which IS canonical in dev-team and only mirrored into
# homebrew-tap/share/lcars-ui/).
# ---------------------------------------------------------------------------
update_team_image_assets() {
  print_section "Refreshing Team Logos and Avatars"

  local share="${FRAMEWORK_DIR}/share" pool="${WORKING_DIR}/avatars"
  local targets=0 written=0 current=0 failed=0
  local t kind src dst f base d

  # Team ids that ship avatars or logos in this release. `ls -d ... || true`
  # (not a bare glob) so "nothing ships either" cannot trip `set -eo pipefail`;
  # `2>/dev/null` swallows the "no such file" noise from whichever of the two
  # globs is empty. The team id is the second-to-last path segment for BOTH
  # glob shapes (`share/personas/<t>/avatars` and `share/terminals/<t>/logos`),
  # so one `awk -F/ '{print $(NF-1)}'` covers both — verified under /bin/bash
  # 3.2 and Homebrew bash 5 (both ship a POSIX-compatible `awk` NF/field
  # semantics; nothing bash-version-specific here, it's pure awk).
  local teams
  teams="$( { ls -d "$share"/personas/*/avatars "$share"/terminals/*/logos 2>/dev/null || true; } \
      | awk -F/ '{print $(NF-1)}' | sort -u )"

  for t in $teams; do
    if ! _xaca0925_valid_team_id "$t"; then
      print_warning "[${t}] Team id contains characters outside [A-Za-z0-9_-] — skipping image asset refresh (path-safety guard)"
      continue
    fi
    # Refresh-only: a team dir that does not exist yet is never created here.
    [ -d "${WORKING_DIR}/${t}" ] || continue
    targets=$((targets + 1))

    for kind in "personas/avatars" "terminals/logos"; do
      src="$share/${kind%%/*}/$t/${kind##*/}"
      dst="${WORKING_DIR}/$t/$kind"
      [ -d "$src" ] || continue
      for f in "$src"/*.png; do
        [ -f "$f" ] || continue
        base="$(basename "$f")"
        for d in "$dst" "$pool"; do
          if cmp -s "$f" "$d/$base" 2>/dev/null; then
            current=$((current + 1))
            continue
          fi
          if [ "$DRY_RUN" = true ]; then
            written=$((written + 1))
            continue
          fi
          if mkdir -p "$d" && cp "$f" "$d/$base"; then
            written=$((written + 1))
          else
            failed=$((failed + 1))
            print_warning "[${t}] could not write ${d}/${base}"
          fi
        done
      done
    done
  done

  local summary_prefix="Team image assets"
  [ "$DRY_RUN" = true ] && summary_prefix="Team image assets (dry run)"
  local summary="${summary_prefix}: ${targets} team(s): ${written} written, ${current} current, ${failed} failed"

  if [ "$failed" -eq 0 ]; then
    print_success "$summary"
  else
    print_warning "$summary"
  fi

  return 0
}

# XACA-0771: Mandatory shared alias files. install_aliases() (install-shell.sh)
# lays down all three of these unconditionally on every fresh install — there
# is no "optional alias file" today. Kept as its own function (mirrors the
# XACA-0673 _xaca0673_mandatory_materialize_basenames pattern) so a FUTURE
# optional/layout-specific alias file can opt out without touching the
# create-vs-skip branching in update_shell_helpers' alias loop below.
# Newline-delimited basenames; exact-line membership test.
_xaca0771_mandatory_alias_basenames() {
  cat <<'EOF'
agent-aliases.sh
cc-aliases.sh
worktree-aliases.sh
EOF
}

# Update shell helpers
update_shell_helpers() {
  print_section "Updating Shell Helpers"

  local updated=0

  # Resolve the homebrew tap share directory (under FRAMEWORK_DIR)
  local tap_share
  tap_share="${FRAMEWORK_DIR}/share"

  # Update kanban-helpers.sh (root of WORKING_DIR).
  # XACA-1095 / XACA-1337: render the FULL kanban-helpers.template.sh (the
  # 61+-function source-of-truth surface — kb-sweep/kb-epic/kb-release*/kb-run/
  # kb-work/kb-pick/kb-recover and the rest of the PR-merge-gate + worktree
  # lifecycle family). It is the ONLY source: the tiny standalone
  # kanban-aliases.sh fallback was retired in XACA-1337, so a missing template
  # takes the warn-and-skip branch below. Install and upgrade keep agreeing:
  # see install_kanban_helpers in libexec/installers/install-kanban.sh; both
  # substitute the same three placeholders.
  local kanban_template="${tap_share}/templates/kanban/kanban-helpers.template.sh"
  local _kanban_src=""
  if [ -f "$kanban_template" ]; then
    _kanban_src="$kanban_template"
  fi
  local kanban_target="${WORKING_DIR}/kanban-helpers.sh"

  if [ -z "$_kanban_src" ]; then
    print_warning "No kanban-helpers source found under ${tap_share} (kanban-helpers.template.sh is missing) — skipping kanban-helpers.sh refresh"
  elif [ ! -f "$kanban_target" ]; then
    # XACA-1095: previously this whole file-refresh block was gated on
    # `[ -f "$kanban_target" ]`, so a MISSING kanban-helpers.sh on an
    # otherwise-installed team produced no output at all — kb-sweep, kb-epic,
    # kb-release*, kb-run/kb-work/kb-pick/kb-recover, and every other kb-*
    # function would simply not exist, with nothing telling the operator why.
    print_warning "kanban-helpers.sh not found at ${kanban_target} — every kb-* function is unavailable on this install."
    print_warning "  Remediation: aiteamforge upgrade --force   (or re-run aiteamforge-setup)"
  else
    # XACA-1095 (Defect B/C root-cause fix): decide staleness by RENDERED
    # CONTENT, never by mtime. `[ "$_kanban_src" -nt "$kanban_target" ]` (the
    # prior check) is unsound against a git-sourced Cellar: `git checkout`
    # only touches the mtime of files that actually changed between tags — a
    # template file unmodified across several release tags keeps whatever
    # mtime it had at its ORIGINAL checkout, which can easily predate (and
    # therefore never be "-nt") a target that was rendered more recently. That
    # silently wedges a consumer on a stale kanban-helpers.sh across every
    # subsequent release with no way for the mtime check to ever self-correct.
    # Measured: two consumer machines' ~/aiteamforge/.installed-version stuck
    # at the 2026-08-18 render across four subsequent Cellar upgrades — see
    # the XACA-1095 plan doc for the full trail. Comparing rendered content
    # instead is correct regardless of either file's mtime and self-heals the
    # moment the shipped template or the placeholder values actually change.
    # PR #836 [Review]: render+validate now goes through the shared
    # _aitf_render_template helper (defined above update_templates). Behaviour
    # is unchanged and every XACA-1095 property is preserved BY the helper:
    # the temp is created as a SIBLING of the target so the final install is an
    # atomic same-filesystem rename (a cross-filesystem mv degrades to
    # copy+unlink, reopening the torn-write window), and the render is
    # validated line-for-line against its source before it becomes eligible to
    # install, so a short/failed sed can never be renamed over a working file.
    # Factoring it also fixed a real divergence: the copy of this block in
    # update_templates had asserted a flat install mode over a heterogeneous
    # target set. The helper additionally escapes the substituted values, which
    # this site never did.
    local _kanban_rendered="" _kanban_render_rc=0
    _kanban_rendered="$(_aitf_render_template "$_kanban_src" "$kanban_target" sibling)" || _kanban_render_rc=$?
    if [ "$_kanban_render_rc" -eq 1 ]; then
      print_warning "Could not create a temp file to compare kanban-helpers.sh against the shipped template — skipping refresh check this run"
    elif [ "$_kanban_render_rc" -eq 3 ]; then
      # subitem XACA-1120-030 (PR #836 review): rc 3 means a substituted value
      # contains a newline (see _aitf_render_template) — a refusal-to-render
      # safety check, not a short/failed render. update_templates() already
      # reports these as distinct outcomes; this site was collapsing rc 3 into
      # the generic "incomplete file" message below, which names the wrong
      # reason.
      print_warning "Refusing to render kanban-helpers.sh: a substituted value contains a newline, which cannot be expressed safely in the substitution - leaving the existing copy untouched."
    else
      # PR #836 review (subitem XACA-1120-029): _kanban_render_ok was
      # assigned WITHOUT `local`, leaking into global scope while its
      # siblings _kanban_rendered/_kanban_render_rc are properly scoped above.
      local _kanban_render_ok=1
      [ "$_kanban_render_rc" -eq 0 ] || _kanban_render_ok=0

      if [ "$_kanban_render_ok" -eq 0 ]; then
        print_warning "Refusing to install kanban-helpers.sh: rendering $(basename "$_kanban_src") produced an incomplete file - leaving the existing copy untouched."
        print_warning "  The installed copy may still be stale. Re-run: aiteamforge upgrade --non-interactive"
        rm -f "$_kanban_rendered"
      elif [ "$FORCE" != true ] && cmp -s "$_kanban_rendered" "$kanban_target"; then
        rm -f "$_kanban_rendered"
        # XACA-1120: this branch used to print NOTHING, "matching this
        # function's existing quiet convention for a no-op file". That silence
        # is what made the defect unfalsifiable from a log. kanban-helpers.sh
        # is the single highest-consequence rendered file in the product (it
        # carries kb-sweep, the PR merge gate), and an operator reading an
        # upgrade log could not distinguish these three states:
        #   (a) rendered, verified byte-identical  -> nothing printed
        #   (b) never reached this code path       -> nothing printed
        #   (c) skipped by an earlier guard        -> nothing printed
        # All three looked the same, and the only "templates" line in the whole
        # log came from update_templates(), a phase that does not handle this
        # file at all. XACA-1120 was filed against that phase as a result.
        # An affirmative no-op line costs one line of output and makes the
        # question "did the render actually run?" answerable.
        print_success "kanban-helpers.sh already current (verified against $(basename "$_kanban_src"))"
      elif [ "$DRY_RUN" = true ]; then
        echo "Would update: kanban-helpers.sh (from $(basename "$_kanban_src")) — installed copy differs from the shipped template"
        updated=$((updated + 1))
        rm -f "$_kanban_rendered"
      else
        print_info "Updating kanban-helpers.sh (from $(basename "$_kanban_src"))..."
        # XACA-1095 [Review] (PR #820): install by atomic rename, NOT `cat > target`.
        # `>` truncates the target before writing, so an interrupted or short write
        # leaves a TRUNCATED kanban-helpers.sh on disk — which is the precise failure
        # state this ticket exists to fix, and strictly worse than the stale-but-working
        # file being replaced. chmod the temp first so the mode lands with the rename.
        # XACA-1095 [Review] (PR #820): set the mode EXPLICITLY to 755, never
        # symbolic `+x`. mktemp creates at 0600 regardless of umask, and symbolic
        # `+x` on 0600 yields 0711 (rwx--x--x) — execute without read. Because
        # `mv` preserves the source's mode across the rename, that mode would land
        # on the installed file and silently strip group/other READ, which a shell
        # script needs in order to be sourced at all. The old `cat > target` could
        # not regress this because it wrote through the target's existing inode and
        # only ever added +x. 755 is the canonical mode: it is what a fresh install
        # produces (sed > target under a 022 umask, then chmod +x) and what the
        # live consumers actually carry (-rwxr-xr-x, measured).
        if _aitf_install_rendered "$_kanban_rendered" "$kanban_target" 755; then
          print_success "Updated kanban-helpers.sh"
          updated=$((updated + 1))
        else
          # XACA-1095 (Defect C): fail LOUDLY, and name the actual remediation
          # — the doctor's `--fix` is an unimplemented placeholder today, so a
          # message that just says "run doctor --fix" would send the operator
          # nowhere. Give the literal command instead.
          print_warning "Failed to write ${kanban_target} — installed kanban-helpers.sh may now be STALE or MISSING relative to the shipped template."
          print_warning "  Manual remediation: sed -e 's|{{AITEAMFORGE_DIR}}|${WORKING_DIR}|g' -e 's|{{SHARED_DEV_ROOT}}|${SHARED_DEV_ROOT:-/Users/Shared/Development}|g' -e 's|{{ORG_NAME}}|${ORG_NAME:-}|g' \"${_kanban_src}\" > \"${kanban_target}\" && chmod +x \"${kanban_target}\""
        fi
        rm -f "$_kanban_rendered"
      fi
    fi
  fi

  # Update alias files under share/aliases/
  #
  # Routed through the shared _aitf_render_template / _aitf_install_rendered
  # helpers (subitem XACA-1120-031, PR #836 review). This loop used to do its
  # own inline `sed -e "s|{{AITEAMFORGE_DIR}}|${WORKING_DIR}|g" source > target`,
  # which had every problem the shared helpers exist to close, all three
  # flagged in the same review comment: (1) no _aitf_sed_repl_escape -- a `|`
  # or `&` in WORKING_DIR would terminate the substitution early or expand to
  # the whole match, the same bug this PR already fixed at the update_templates
  # and kanban-helpers render sites; (2) no render validation -- a short/failed
  # sed could install a truncated file with nothing checking it; (3) `>`
  # truncates the target before writing, so an interrupted write leaves a
  # TRUNCATED alias file on disk rather than the atomic same-filesystem rename
  # kanban-helpers.sh already gets. Going through the shared helpers also fixes
  # a real latent bug as a side effect: the inline sed only ever substituted
  # {{AITEAMFORGE_DIR}}, so agent-aliases.sh and cc-aliases.sh -- both of which
  # also carry {{ORG_NAME}} -- were installing with that placeholder left
  # LITERAL on every create/refresh. _aitf_render_template substitutes the
  # three CANONICAL placeholders ({{AITEAMFORGE_DIR}}, {{SHARED_DEV_ROOT}},
  # {{ORG_NAME}}) -- it does NOT substitute {{ORG_SLUG}} (PR #836 review round
  # 4, subitem XACA-1120-036: an earlier pass here claimed "all three
  # placeholders the shipped templates use", which a grep for {{ORG_SLUG}}
  # falsifies). That placeholder is left LITERAL by this change too, exactly
  # like {{ORG_NAME}} was before it. Substituting {{ORG_SLUG}} is XACA-1127's
  # territory, not this ticket's.
  #
  # Correction (subitem XACA-1120-041): the "27 times ... cc-aliases.sh alone"
  # figure this comment previously carried was itself wrong, and wrong in the
  # exact shape this ticket kept finding elsewhere -- `grep -c '{{ORG_SLUG}}'
  # cc-aliases.sh` counts matching LINES (27), not occurrences. Re-measured
  # with `grep -o '{{ORG_SLUG}}' cc-aliases.sh | wc -l`: 44 occurrences in
  # cc-aliases.sh, and it is not "alone" -- {{ORG_SLUG}} appears in 7 shipped
  # template files, 63 occurrences total (agent-aliases.sh 1, cc-aliases.sh
  # 44, claude-md-global.template 9,
  # statusline-command.sh 2, kanban-helpers.template.sh 5,
  # secrets.env.template 1). XACA-1337 retired the former seventh file (a
  # standalone kanban aliases file carrying 1), so the shipped set is now
  # 6 files / 62 occurrences. Non-blocking here (nothing in this function
  # depends on the count), but an under-counted footprint could under-scope
  # XACA-1127, which owns the actual substitution.
  local aliases_dir="${WORKING_DIR}/share/aliases"
  local templates_dir="${tap_share}/templates/aliases"
  local alias_files=(
    "agent-aliases.sh"
    "cc-aliases.sh"
    "worktree-aliases.sh"
  )

  for alias_file in "${alias_files[@]}"; do
    local source="${templates_dir}/${alias_file}"
    local target="${aliases_dir}/${alias_file}"

    if [ ! -f "$source" ]; then
      continue
    fi

    if [ ! -f "$target" ]; then
      # XACA-0771: the target is missing. Prior behavior was an unconditional
      # `continue` here — upgrade NEVER created a missing alias file, only
      # refreshed one that already existed. That stranded any box whose
      # share/aliases/cc-aliases.sh was never laid down (pre-XACA-0494 install)
      # or got deleted: cc-aliases.sh defines the `cc` alias that redirects the
      # bare `cc` command away from /usr/bin/cc (clang) — without it, `cc`
      # silently falls through to clang and the box never notices until a
      # script assuming the alias breaks. Only the MANDATORY set (see
      # _xaca0771_mandatory_alias_basenames above) is created from absent; a
      # future non-mandatory/layout-specific alias file still opts out via
      # `continue`, matching the update_runtime_helpers XACA-0673 convention.
      case $'\n'"$(_xaca0771_mandatory_alias_basenames)"$'\n' in
        *$'\n'"${alias_file}"$'\n'*) : ;;   # mandatory — materialize it
        *) continue ;;                       # optional — skip if absent
      esac

      print_info "Creating share/aliases/${alias_file} (was missing)..."
      # subitem XACA-1120-037 (PR #836 review round 3): this mkdir must NOT run
      # under --dry-run. A dry run's placement is "tmpdir" (below) precisely so
      # it never touches the live directory tree -- an unconditional mkdir here
      # created aliases_dir on disk anyway, contradicting that rationale and
      # mutating the filesystem on a run whose entire point is to not mutate it.
      local _alias_placement="sibling"
      if [ "$DRY_RUN" = true ]; then
        _alias_placement="tmpdir"
      else
        mkdir -p "$aliases_dir"
      fi
      local _alias_rendered="" _alias_rc=0
      _alias_rendered="$(_aitf_render_template "$source" "$target" "$_alias_placement")" || _alias_rc=$?
      if [ "$_alias_rc" -eq 1 ]; then
        print_warning "Could not create a temp file to render ${alias_file} - skipping"
      elif [ "$_alias_rc" -eq 3 ]; then
        print_warning "Refusing to render ${alias_file}: a substituted value contains a newline, which cannot be expressed safely in the substitution - not created"
      elif [ "$_alias_rc" -ne 0 ]; then
        print_warning "Refusing to create ${alias_file}: rendering produced an incomplete file"
      elif [ "$DRY_RUN" = true ]; then
        echo "Would create: share/aliases/${alias_file} (was missing)"
        updated=$((updated + 1))
        rm -f "$_alias_rendered"
      else
        # New file, nothing to preserve -- explicit 755, matching the prior
        # `chmod +x` intent and kanban-helpers.sh's own create/refresh mode.
        if _aitf_install_rendered "$_alias_rendered" "$target" 755; then
          print_success "Created share/aliases/${alias_file}"
          updated=$((updated + 1))
        else
          print_warning "Could not install rendered ${alias_file} - not created"
          rm -f "$_alias_rendered"
        fi
      fi
      continue
    fi

    if [ "$source" -nt "$target" ] || [ "$FORCE" = true ]; then
      print_info "Updating share/aliases/${alias_file}..."

      local _alias_placement="sibling"
      [ "$DRY_RUN" = true ] && _alias_placement="tmpdir"
      local _alias_rendered="" _alias_rc=0
      _alias_rendered="$(_aitf_render_template "$source" "$target" "$_alias_placement")" || _alias_rc=$?
      if [ "$_alias_rc" -eq 1 ]; then
        print_warning "Could not create a temp file to render ${alias_file} - skipping refresh this run"
      elif [ "$_alias_rc" -eq 3 ]; then
        print_warning "Refusing to render ${alias_file}: a substituted value contains a newline, which cannot be expressed safely in the substitution - leaving the existing copy untouched"
      elif [ "$_alias_rc" -ne 0 ]; then
        print_warning "Refusing to install ${alias_file}: rendering produced an incomplete file - leaving the existing copy untouched"
      elif [ "$DRY_RUN" = true ]; then
        echo "Would update: share/aliases/${alias_file}"
        updated=$((updated + 1))
        rm -f "$_alias_rendered"
      else
        # PRESERVE the existing mode -- never assert one. Fails CLOSED (see
        # _aitf_install_rendered) if the target's current mode can't be read.
        if _aitf_install_rendered "$_alias_rendered" "$target" preserve; then
          print_success "Updated share/aliases/${alias_file}"
          updated=$((updated + 1))
        else
          print_warning "Could not install rendered ${alias_file} - existing copy left in place"
          rm -f "$_alias_rendered"
        fi
      fi
    fi
  done

  # XACA-0771: assert-present — verify every mandatory alias file actually
  # exists on disk after the create/refresh loop above. This is a loud warning,
  # not a hard failure (mirrors the fail-soft stance of update_knowledge_repo /
  # update_knowledge_sync): a still-missing file here means the shipped
  # template itself was absent from this Cellar payload (the `[ ! -f "$source"
  # ] && continue` guard above would otherwise let that pass silently).
  # Skipped under --dry-run, since nothing was actually materialized to check.
  if [ "$DRY_RUN" = false ]; then
    local _mandatory_alias
    for _mandatory_alias in $(_xaca0771_mandatory_alias_basenames); do
      if [ ! -f "${aliases_dir}/${_mandatory_alias}" ]; then
        print_warning "Mandatory alias file still missing after upgrade: ${aliases_dir}/${_mandatory_alias}"
      fi
    done
  fi

  # Update update_claude_agent.sh
  local agent_src="${tap_share}/scripts/update_claude_agent.sh"
  local agent_target="${WORKING_DIR}/update_claude_agent.sh"
  if [ -f "$agent_src" ] && [ -f "$agent_target" ]; then
    if [ "$agent_src" -nt "$agent_target" ] || [ "$FORCE" = true ]; then
      print_info "Updating update_claude_agent.sh..."
      if [ "$DRY_RUN" = false ]; then
        _aitf_atomic_write_script "$agent_target" cat "$agent_src"
        print_success "Updated update_claude_agent.sh"
        updated=$((updated + 1))
      else
        echo "Would update: update_claude_agent.sh"
        updated=$((updated + 1))
      fi
    fi
  fi

  if [ $updated -eq 0 ]; then
    print_success "All shell helpers up to date"
  else
    # DRY_RUN never installs anything -- `updated` is incremented by the
    # "Would update"/"Would create" dry-run branches above too, so this line
    # said "Updated" (past tense) for a run that installed nothing (subitem
    # XACA-1120-027, PR #836 review -- the same pattern already fixed in
    # update_templates' own summary).
    if [ "$DRY_RUN" = true ]; then
      print_success "Would update ${updated} helper(s)"
    else
      print_success "Updated ${updated} helper(s)"
      print_info "Reload shell or run: source ~/.zshrc"
    fi
  fi
}

# XACA-0771: Mandatory ~/.claude/hooks files, relative to ${CLAUDE_CONFIG_DIR}/hooks/.
# Kept as its own function (mirrors _xaca0673_mandatory_materialize_basenames /
# _xaca0771_mandatory_alias_basenames) so update_claude_hooks' assert-present
# check has a single source of truth for "which hook files must exist". This
# set intentionally EXCLUDES damage-control/README.md and the
# damage-control/test-*.py files: install_hooks() (install-claude-config.sh)
# copies every file under templates/claude/hooks/damage-control/ verbatim
# (docs and tests included — that behavior is unchanged by this ticket), but
# only the three *-damage-control.py scripts and block-icloud-paths.py /
# inject-time-context.sh are actually WIRED as hooks in settings.json.template
# — those are the files whose absence breaks a live hook, so those are the
# ones worth a loud warning if still missing after materialize.
# XACA-1604: damage-control/_kanban_auth.py is mandatory too. It is not wired
# in settings.json, but the edit and write hooks import it, and without it they
# fail CLOSED (every edit and write blocked), so its absence breaks live hooks.
_xaca0771_mandatory_hook_basenames() {
  cat <<'EOF'
inject-time-context.sh
block-icloud-paths.py
damage-control/_kanban_auth.py
damage-control/bash-tool-damage-control.py
damage-control/edit-tool-damage-control.py
damage-control/write-tool-damage-control.py
EOF
}

# XACA-0771: ~/.claude/hooks materialization on the UPGRADE path.
#
# install_hooks() (libexec/installers/install-claude-config.sh) lays down the
# mandatory hook files (damage-control/*, block-icloud-paths.py, and — after
# this same ticket's install-side fix — inject-time-context.sh) into
# ${CLAUDE_CONFIG_DIR}/hooks/. Its ONLY call site was install_claude_config(),
# reached from aiteamforge-setup.sh on a FRESH INSTALL. `aiteamforge upgrade`
# had NO function that ever touched ~/.claude/hooks — same bug class as
# XACA-0751 (update_knowledge_repo) / XACA-0761 (update_knowledge_sync):
# install-time-only provisioning the upgrade path never learned about.
# Confirmed root cause: settings.json.template wires
# {{CLAUDE_CONFIG_DIR}}/hooks/inject-time-context.sh as a UserPromptSubmit
# hook, so a box whose hooks/ directory predates that file (or lost it) runs
# with time-context injection silently broken, and `aiteamforge upgrade` never
# re-materialized it.
#
# We REUSE install_hooks() verbatim (same idiom as update_knowledge_repo /
# update_knowledge_sync reusing their installer counterparts) instead of
# re-implementing the copy+chmod+template-substitution logic here. install_hooks
# already: creates ${hooks_dir} and damage-control/ if absent, copies every
# damage-control/* file (this ticket does not change what damage-control/
# ships), skips a target only when it exists AND is read-only (never silently
# clobbers a locked-down file), and applies {{...}} template substitution to
# any *.sh/*.py under hooks_dir afterward. Because install_hooks unconditionally
# cp's rather than "only if missing", calling it here BOTH creates missing
# mandatory files (the defect this ticket fixes) AND refreshes already-present
# ones with the latest shipped content — the same "materialize-if-missing,
# refresh-if-present" contract XACA-0673 established for update_runtime_helpers.
#
# Runs in a SUBSHELL for the identical two reasons update_knowledge_repo /
# update_knowledge_sync document: (1) install-claude-config.sh opens with
# `set -euo pipefail`; sourcing it in-process would leak `set -u` into this
# `set -eo` (no -u) upgrade script and abort on the next unset variable, and
# (2) fail-soft — the nightly auto-upgrade LaunchAgent runs unattended, so a
# sourcing error or unexpected non-zero exit must never abort the parent
# upgrade.
#
# AITEAMFORGE_DIR / TEMPLATE_DIR are neither read from nor exported by the
# rest of this script, so — like update_knowledge_sync's AITEAMFORGE_DIR /
# INSTALL_ROOT — they are set explicitly inside the subshell from this
# script's own WORKING_DIR / FRAMEWORK_DIR before sourcing. CLAUDE_CONFIG_DIR
# is deliberately NOT set here: install-claude-config.sh's own top-of-file
# precedence (XACA-0773) honors a caller/test-exported CLAUDE_CONFIG_DIR
# override verbatim (the sandbox/test seam), and otherwise falls back to the
# real $HOME/.claude — exactly what production `aiteamforge upgrade` needs.
# Do NOT call install_claude_config() (the full installer entrypoint) — that
# would also touch settings.json, skills, personas, tmux.conf, etc. This
# function's job is ONLY the hook files.
update_claude_hooks() {
  print_section "Updating Claude Code Hooks"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping Claude Code hooks refresh"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "Would ensure ~/.claude/hooks/{inject-time-context.sh,block-icloud-paths.py,damage-control/*} are present and current"
    return 0
  fi

  print_info "Ensuring Claude Code hooks are present and current (idempotent; fail-soft)..."

  # Subshell isolates install-claude-config.sh's `set -u` (see rationale
  # above); AITEAMFORGE_DIR / TEMPLATE_DIR are set here — not exported — so
  # they apply only inside this subshell and never leak into the rest of the
  # upgrade run. Any caller/test-exported CLAUDE_CONFIG_DIR is inherited
  # unchanged (subshells inherit the parent's exported environment).
  if (
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      install_hooks
    ); then
    print_success "Claude Code hooks check complete"
  else
    print_warning "Claude Code hooks refresh skipped (non-fatal; upgrade continues)"
  fi

  # XACA-0771: assert-present — verify every mandatory hook file actually
  # exists on disk after the materialize attempt above. Loud warning, not a
  # hard failure (same fail-soft stance as the rest of this function): a
  # still-missing file here means the subshell above errored partway through,
  # or the shipped template itself was absent from this Cellar payload. This
  # mirrors install-claude-config.sh's own CLAUDE_CONFIG_DIR precedence
  # (XACA-0773) exactly, so the path checked here is the SAME path install_hooks
  # actually wrote to. Skipped under --dry-run (nothing was materialized).
  local _assert_config_dir
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    _assert_config_dir="$CLAUDE_CONFIG_DIR"
  elif [ "${CLAUDE_SANDBOX:-0}" = "1" ]; then
    _assert_config_dir="${WORKING_DIR}/.claude-staging"
  else
    _assert_config_dir="$HOME/.claude"
  fi
  local _hooks_check_dir="${_assert_config_dir}/hooks"
  local _mandatory_hook
  for _mandatory_hook in $(_xaca0771_mandatory_hook_basenames); do
    if [ ! -f "${_hooks_check_dir}/${_mandatory_hook}" ]; then
      print_warning "Mandatory Claude Code hook still missing after refresh: ${_hooks_check_dir}/${_mandatory_hook}"
    fi
  done

  return 0
}

# XACA-1159: ~/.claude/CLAUDE.md refresh on the UPGRADE path.
#
# The global CLAUDE.md, rendered by install_global_claude_md()
# (libexec/installers/install-claude-config.sh) from
# share/templates/claude/claude-md-global.template, had NO function anywhere
# in the 20+ update_* run sequence that ever touched it again after a fresh
# install -- same bug class, and the SAME PATTERN, as update_claude_hooks
# (XACA-0771) / update_team_personas (XACA-0925) / update_knowledge_repo
# (XACA-0751) / update_knowledge_sync (XACA-0761): install-time-only
# provisioning the upgrade path never learned about. Measured on
# darren-m4-mini: the installed CLAUDE.md still read the pre-rename kb-*
# command list (mtime 2026-06-02), several releases stale, and
# `update_templates()` -- the only other phase that touches *.template files
# -- explicitly does not cover this one: its target path is
# ${WORKING_DIR}/config/<name>, not ${CLAUDE_CONFIG_DIR}/CLAUDE.md.
#
# Unlike hooks/personas/knowledge-repo, this file's content is USER-FACING
# prose the file itself invites customization of, so the naive
# "reuse install_global_claude_md() verbatim" fix from those precedents is
# actively wrong here -- it always overwrites (backing up first, but still
# unconditionally). Doing that on every unattended nightly auto-upgrade would
# silently clobber any hand edit a user ever made to their own CLAUDE.md. The
# XACA-1159 fix is therefore the same REUSE idiom wrapped in a receipt-based
# overwrite guard: reuse apply_template() (byte-for-byte identical rendering
# to what a fresh install would produce) but only ever install the result
# when the live file is PROVEN pristine first. See
# _xaca1159_refresh_global_claude_md() in install-claude-config.sh for the
# full three-provenance rationale (pristine / user-customized / hand-authored)
# and the historical-bootstrap mechanism for boxes that predate the receipt.
#
# Runs in a SUBSHELL for the identical two reasons update_claude_hooks /
# update_knowledge_repo / update_knowledge_sync document: (1)
# install-claude-config.sh opens with `set -euo pipefail`; sourcing it
# in-process would leak `set -u` into this script's `set -eo` (no -u) and
# abort on the next unset variable, and (2) fail-soft -- the nightly
# auto-upgrade LaunchAgent runs unattended, so a sourcing error or unexpected
# non-zero exit here must never abort the parent upgrade.
#
# AITEAMFORGE_DIR / TEMPLATE_DIR are set explicitly inside the subshell from
# this script's own WORKING_DIR / FRAMEWORK_DIR (neither is read from nor
# exported by the rest of this script) -- identical to update_claude_hooks.
# CLAUDE_CONFIG_DIR is deliberately NOT set here: install-claude-config.sh's
# own top-of-file precedence (XACA-0773) honors a caller/test-exported
# CLAUDE_CONFIG_DIR override verbatim (the sandbox/test seam), and otherwise
# falls back to the real $HOME/.claude -- exactly what production
# `aiteamforge upgrade` needs.
#
# Do NOT call install_claude_config() (the full installer entrypoint) -- that
# would also touch settings.json, skills, personas, tmux.conf, etc. This
# function's job is ONLY the global CLAUDE.md file, and only via the guarded
# refresh helper -- never install_global_claude_md() itself, which has no
# overwrite guard and is the fresh-install-only entrypoint.
update_global_claude_md() {
  print_section "Updating Global CLAUDE.md"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping global CLAUDE.md refresh"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "Would check ~/.claude/CLAUDE.md against the shipped template (via its render receipt, or a historical-render bootstrap if no receipt exists yet) and refresh it only if proven pristine-but-stale; a customized or hand-authored file would be left untouched"
    return 0
  fi

  print_info "Checking global CLAUDE.md against the shipped template (idempotent; fail-soft; never overwrites a customized file)..."

  # Subshell isolates install-claude-config.sh's `set -u` (see rationale
  # above); AITEAMFORGE_DIR / TEMPLATE_DIR are set here — not exported — so
  # they apply only inside this subshell and never leak into the rest of the
  # upgrade run. Any caller/test-exported CLAUDE_CONFIG_DIR is inherited
  # unchanged (subshells inherit the parent's exported environment), and so
  # is every function already defined in this script (e.g. _aitf_file_mode,
  # used by _xaca1159_refresh_global_claude_md to preserve the live file's
  # mode on refresh) — command substitution forks a child of THIS process.
  local _xaca1159_result="" _xaca1159_rc=0
  _xaca1159_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1159_refresh_global_claude_md
    )" && _xaca1159_rc=0 || _xaca1159_rc=$?

  case "$_xaca1159_rc" in
    0) print_success "${_xaca1159_result:-Global CLAUDE.md already current}" ;;
    2) print_success "${_xaca1159_result:-Global CLAUDE.md refreshed from shipped template}" ;;
    3) print_warning "${_xaca1159_result:-Global CLAUDE.md left untouched — differs from our records (user-customized or hand-authored)}" ;;
    *) print_warning "${_xaca1159_result:-Global CLAUDE.md refresh skipped (non-fatal; upgrade continues)}" ;;
  esac

  return 0
}

# XACA-1669: ~/.tmux.conf refresh on the UPGRADE path.
#
# install_tmux_conf() (libexec/installers/install-claude-config.sh) renders
# share/templates/claude/tmux.conf, but its only caller is install_claude_config()
# via `aiteamforge setup`. Nothing in the upgrade run sequence ever touched
# ~/.tmux.conf again, so a changed template (the two-line tab bar) never reached
# an installed box -- same install-time-only bug class as XACA-1159 /
# XACA-0771 / XACA-0925.
#
# Why this does NOT call install_claude_config() (nor install_tmux_conf()):
# the former also rewrites settings.json, skills, personas, etc. (the update
# paths above own those, each with their own guards), and the latter overwrites
# unconditionally -- it even REMOVES a symlinked ~/.tmux.conf. Unattended
# nightly upgrades must do neither. We reuse only apply_template() and the
# receipt-guarded _xaca1669_refresh_tmux_conf() (a copy of the XACA-1159
# design): refresh only a file PROVEN pristine, leave customized/symlinked
# files alone and offer ~/.tmux.conf.new to diff against.
#
# Subshell + fail-soft for the same reasons as update_global_claude_md: the
# installer opens with `set -euo pipefail`, and an error here must never abort
# the parent upgrade. Running tmux servers are reloaded ONLY when the file
# actually changed (rc 2).
update_tmux_conf() {
  print_section "Updating tmux.conf"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping tmux.conf refresh"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "Would check ~/.tmux.conf against the shipped template (via its render receipt, or a shipped-render sha256 bootstrap if no receipt exists yet) and refresh it only if proven pristine-but-stale, then reload running tmux servers; a customized or symlinked file would be left untouched"
    return 0
  fi

  print_info "Checking ~/.tmux.conf against the shipped template (idempotent; fail-soft; never overwrites a customized file)..."

  local _xaca1669_result="" _xaca1669_rc=0
  _xaca1669_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1669_refresh_tmux_conf
    )" && _xaca1669_rc=0 || _xaca1669_rc=$?

  case "$_xaca1669_rc" in
    0) print_success "${_xaca1669_result:-tmux.conf already current}" ;;
    2) print_success "${_xaca1669_result:-tmux.conf refreshed from shipped template}"
       # XACA-1669-005: file changed -> reload running servers (fail-soft).
       local _xaca1669_reload="" _xaca1669_reload_rc=0
       _xaca1669_reload="$(
           AITEAMFORGE_DIR="${WORKING_DIR}"
           TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
           export AITEAMFORGE_DIR TEMPLATE_DIR
           # shellcheck source=/dev/null
           source "$installer" >/dev/null 2>&1
           _xaca1669_reload_tmux_servers
         )" && _xaca1669_reload_rc=0 || _xaca1669_reload_rc=$?
       if [ "$_xaca1669_reload_rc" -eq 0 ]; then
         print_info "tmux: ${_xaca1669_reload:-reload skipped}"
       elif [ "$_xaca1669_reload_rc" -eq 3 ]; then
         # XACA-1669-025: servers that use ~/.tmux.conf rejected the new file.
         # Say so loudly (the summary alone reads like a quiet no-op); never fatal.
         local _xaca1669_nfail=""
         _xaca1669_nfail="$(printf '%s' "$_xaca1669_reload" | sed -n 's/.* \([0-9][0-9]*\) failed to source.*/\1/p')"
         print_info "tmux: ${_xaca1669_reload:-reload incomplete}"
         print_warning "tmux: ${_xaca1669_nfail:-some} running server(s) failed to source the refreshed ~/.tmux.conf and kept their OLD config (the new file is on disk and applies at their next start; check it with: tmux source-file ~/.tmux.conf)"
       else
         print_warning "tmux server reload skipped (non-fatal; new config applies on next tmux start)"
       fi
       ;;
    3) print_warning "${_xaca1669_result:-tmux.conf left untouched — differs from our records (user-customized or symlinked)}" ;;
    4) print_info "${_xaca1669_result:-~/.tmux.conf is not installed (nothing to refresh)}" ;;
    *) print_warning "${_xaca1669_result:-tmux.conf refresh skipped (non-fatal; upgrade continues)}" ;;
  esac

  return 0
}

# XACA-1926: ~/.claude/statusline-command.sh on the UPGRADE path.
#
# install_statusline() (install-claude-config.sh) runs only from a fresh
# `aiteamforge setup`, so no shipped statusline change (XACA-1687's fleet system
# name) ever reached an installed Mac. Same design as update_tmux_conf: reuse
# apply_template() via the receipt-guarded _xaca1926_refresh_statusline(),
# refresh only a file PROVEN pristine, leave customized/symlinked files alone
# with a statusline-command.sh.new beside them. Claude Code re-runs the script on
# every refresh, so a running session picks the new file up by itself: nothing
# to reload. Subshell + fail-soft: an error here never aborts the upgrade.
update_statusline() {
  print_section "Updating Claude statusline"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping statusline refresh"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "Would check ~/.claude/statusline-command.sh against the shipped template (via its render receipt, or a shipped-template sha256 bootstrap if no receipt exists yet) and refresh it only if proven pristine-but-stale; a customized or symlinked file would be left untouched"
    return 0
  fi

  print_info "Checking the Claude statusline against the shipped template (idempotent; fail-soft; never overwrites a customized file)..."

  local _xaca1926_result="" _xaca1926_rc=0
  _xaca1926_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1926_refresh_statusline
    )" && _xaca1926_rc=0 || _xaca1926_rc=$?

  case "$_xaca1926_rc" in
    0) print_success "${_xaca1926_result:-Statusline already current}" ;;
    2) print_success "${_xaca1926_result:-Statusline refreshed from shipped template}" ;;
    3) print_warning "${_xaca1926_result:-Statusline left untouched — differs from our records (user-customized or symlinked)}" ;;
    4) print_info "${_xaca1926_result:-No Claude statusline installed (nothing to refresh)}" ;;
    *) print_warning "${_xaca1926_result:-Statusline refresh skipped (non-fatal; upgrade continues)}" ;;
  esac

  return 0
}

# XACA-1283: ~/.claude/settings.json on the UPGRADE path.
#
# install_settings_json() (install-claude-config.sh) renders and merges
# settings.json.template, but its ONLY call site is install_claude_config(),
# reached from `aiteamforge setup`. Before this function the upgrade run
# sequence never touched settings.json, so a key added to the template never
# reached an already-installed box -- same install-time-only
# bug class as update_claude_hooks (XACA-0771) / update_global_claude_md
# (XACA-1159).
#
# Routes through the FILL-ABSENT helper, never install_settings_json(): the
# setup merge is template-wins and replaces arrays wholesale, which on an
# unattended nightly run would reset user-tuned values and drop box-local
# permission entries. WHICH keys it manages lives in ONE place:
# _xaca1283_upgrade_settings_key_paths() in install-claude-config.sh -- do not
# name keys here. Every outcome logs one "settings-keys:" line (greppable in
# auto-upgrade.log). See _xaca1283_refresh_settings_json_keys() for the full
# rationale. Same subshell/fail-soft/CLAUDE_CONFIG_DIR
# rationale as update_global_claude_md above.
update_claude_settings() {
  print_section "Updating Claude Code settings.json"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping settings.json refresh"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "settings-keys: dry-run (would add any ABSENT upgrade-managed keys to ~/.claude/settings.json from the shipped template; existing values, including user-changed ones, would be left as they are)"
    # XACA-1227: read-only report (no backup, no receipt, no temp beside the target).
    local _xaca1227_dry=""
    _xaca1227_dry="$(
        AITEAMFORGE_DIR="${WORKING_DIR}"
        TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
        export AITEAMFORGE_DIR TEMPLATE_DIR
        # shellcheck source=/dev/null
        source "$installer" >/dev/null 2>&1
        _xaca1227_remove_legacy_template_plugins --dry-run
      )" || true
    echo "${_xaca1227_dry:-legacy-plugins: dry-run (could not evaluate)}"
    # XACA-1753: same read-only evaluation for hook registrations -- computes and
    # prints what WOULD be added (count + commands); no temp beside the target, no backup.
    local _xaca1753_dry=""
    _xaca1753_dry="$(
        AITEAMFORGE_DIR="${WORKING_DIR}"
        TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
        export AITEAMFORGE_DIR TEMPLATE_DIR
        # shellcheck source=/dev/null
        source "$installer" >/dev/null 2>&1
        _xaca1753_refresh_settings_hooks --dry-run
      )" || true
    echo "${_xaca1753_dry:-settings-hooks: dry-run (could not evaluate)}"
    return 0
  fi

  print_info "Filling absent upgrade-managed keys in settings.json (idempotent; fail-soft; never overrides an existing value)..."

  local _xaca1283_result="" _xaca1283_rc=0
  _xaca1283_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1283_refresh_settings_json_keys
    )" && _xaca1283_rc=0 || _xaca1283_rc=$?

  case "$_xaca1283_rc" in
    0) print_success "${_xaca1283_result:-settings-keys: added=0 (no-op)}" ;;
    2) print_success "${_xaca1283_result:-settings-keys: added (count unavailable)}" ;;
    3) print_warning "${_xaca1283_result:-settings-keys: untouched}" ;;
    *) print_warning "${_xaca1283_result:-settings-keys: skipped (non-fatal; upgrade continues)}" ;;
  esac

  # XACA-1227: one-time, receipt-guarded removal of the 5 enabledPlugins keys
  # the pre-fix template force-enabled. Single source of truth for the id list,
  # receipt (v2 set keyed by canonical settings path, written BEFORE the file
  # write) and backup rules: _xaca1227_remove_legacy_template_plugins() in
  # install-claude-config.sh. Same subshell/fail-soft pattern as above.
  # XACA-1774: legacy ids that are INSTALLED here (plugin registry under
  # $CLAUDE_CONFIG_DIR/plugins) are kept (kept-installed=...); an unreadable
  # registry returns rc 3 (untouched, no receipt; the next upgrade retries).
  local _xaca1227_result="" _xaca1227_rc=0
  _xaca1227_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1227_remove_legacy_template_plugins
    )" && _xaca1227_rc=0 || _xaca1227_rc=$?

  case "$_xaca1227_rc" in
    0) print_success "${_xaca1227_result:-legacy-plugins: removed=0 (no-op)}" ;;
    2) print_success "${_xaca1227_result:-legacy-plugins: removed (count unavailable)}" ;;
    3) print_warning "${_xaca1227_result:-legacy-plugins: untouched}" ;;
    *) print_warning "${_xaca1227_result:-legacy-plugins: skipped (non-fatal; upgrade continues)}" ;;
  esac

  # XACA-1753-005: hook REGISTRATIONS. The fill-absent pass above only manages a
  # fixed scalar key list, so the fleet session-guard hooks in the template would
  # otherwise never be wired on an upgraded box (scripts materialised, never run).
  # Add-only union, backed up, idempotent, fail-soft -- see
  # _xaca1753_refresh_settings_hooks() in install-claude-config.sh.
  local _xaca1753_result="" _xaca1753_rc=0
  _xaca1753_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1753_refresh_settings_hooks
    )" && _xaca1753_rc=0 || _xaca1753_rc=$?
  case "$_xaca1753_rc" in
    0) print_success "${_xaca1753_result:-settings-hooks: added=0 (no-op)}" ;;
    2) print_success "${_xaca1753_result:-settings-hooks: added}" ;;
    3) print_warning "${_xaca1753_result:-settings-hooks: untouched}" ;;
    *) print_warning "${_xaca1753_result:-settings-hooks: skipped (non-fatal; upgrade continues)}" ;;
  esac

  return 0
}

# XACA-1605: register the fleet mods marketplace (aiteamforge-mods) and enable the
# mods it lists, on already-installed boxes (the install path only reaches fresh
# installs). Single source of truth for the rules (opt path, add-only-when-key-
# absent, receipt-guarded retirement, user false preserved) is
# _xaca1605_sync_mods() in install-claude-config.sh. Same subshell/fail-soft
# pattern as update_claude_settings. Also warns while the interim
# CLAUDE_CODE_PLUGIN_DIRS copy of a mod is still loaded (double load).
update_claude_mods() {
  print_section "Updating Claude Code fleet mods (aiteamforge-mods)"

  local installer="${LIBEXEC_DIR}/installers/install-claude-config.sh"
  if [ ! -f "$installer" ]; then
    print_warning "install-claude-config.sh not found ($installer) — skipping fleet mods refresh"
    return 0
  fi

  local _xaca1605_flag=""
  [ "$DRY_RUN" = true ] && _xaca1605_flag="--dry-run"

  local _xaca1605_result="" _xaca1605_rc=0
  _xaca1605_result="$(
      AITEAMFORGE_DIR="${WORKING_DIR}"
      TEMPLATE_DIR="${FRAMEWORK_DIR}/share/templates"
      export AITEAMFORGE_DIR TEMPLATE_DIR
      # shellcheck source=/dev/null
      source "$installer" >/dev/null 2>&1
      _xaca1605_sync_mods ${_xaca1605_flag}
    )" && _xaca1605_rc=0 || _xaca1605_rc=$?

  case "$_xaca1605_rc" in
    0|2) print_success "${_xaca1605_result:-claude-mods: added=0 retired=0 (no-op)}" ;;
    *)   print_warning "${_xaca1605_result:-claude-mods: skipped (non-fatal; upgrade continues)}" ;;
  esac

  return 0
}

# XACA-1740: the Claude config dir, using the same precedence as
# install-claude-config.sh (XACA-0773) and update_claude_hooks' assert block:
# a caller/test CLAUDE_CONFIG_DIR wins, then CLAUDE_SANDBOX=1 staging, then
# the real $HOME/.claude. Keep the three in step if the precedence changes.
_xaca1740_claude_config_dir() {
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    printf '%s\n' "$CLAUDE_CONFIG_DIR"
  elif [ "${CLAUDE_SANDBOX:-0}" = "1" ]; then
    printf '%s\n' "${WORKING_DIR}/.claude-staging"
  else
    printf '%s\n' "$HOME/.claude"
  fi
}

# XACA-1740: keep ~/.claude/skills in step with ${WORKING_DIR}/skills.
#
# install_skills() (install-claude-config.sh) makes one symlink per skill,
# ~/.claude/skills/<name> -> ${AITEAMFORGE_DIR}/skills/<name>, at INSTALL time
# only. update_skills() refreshes ${WORKING_DIR}/skills on every upgrade but
# never linked a skill that shipped after the machine's first install, so
# every such skill was silently missing on every consumer (measured on M1Pro,
# M4Mini and M1Mini 2026-11-03: RELNOTES Manager, Team Mission Status).
#
# Rules:
#   - A skill dir with no entry in ~/.claude/skills is linked.
#   - An existing entry is never replaced. A real dir (user-owned or a local
#     skill) and a link that points anywhere else get a warning and are left.
#   - Only DANGLING links that point into ${WORKING_DIR}/skills (we made them;
#     the skill was removed upstream) are pruned. A dangling link pointing
#     elsewhere is not ours and is left alone.
#   - DRY_RUN writes nothing.
#   - Fail-soft: nothing here can abort the upgrade (the script runs set -e).
_xaca1740_link_claude_skills() {
  local skills_src="${WORKING_DIR}/skills"
  local config_dir
  config_dir="$(_xaca1740_claude_config_dir)"
  local skills_dst="${config_dir}/skills"

  if [ ! -d "$skills_src" ]; then
    return 0
  fi

  # A link is "ours" when its target sits directly in the working skills dir,
  # spelled either as given or as its physical path (the working dir can be
  # reached through a symlink).
  local src_physical
  src_physical="$(cd -P "$skills_src" 2>/dev/null && pwd)" || src_physical="$skills_src"

  if [ ! -d "$skills_dst" ]; then
    if [ "$DRY_RUN" = true ]; then
      echo "Would create ${skills_dst}"
    elif ! mkdir -p "$skills_dst" 2>/dev/null; then
      print_warning "Could not create ${skills_dst} — skipping skill links"
      return 0
    fi
  fi

  local linked=0 ok=0 pruned=0 skipped=0
  local skill_dir name entry target target_parent owned

  # Prune dangling links we own first, so a name freed by a removed skill
  # can be relinked in the same run.
  if [ -d "$skills_dst" ]; then
    for entry in "$skills_dst"/*; do
      [ -L "$entry" ] || continue
      [ -e "$entry" ] && continue
      target="$(readlink "$entry" 2>/dev/null)" || continue
      target_parent="$(dirname "$target")"
      if [ "$target_parent" != "$skills_src" ] && [ "$target_parent" != "$src_physical" ]; then
        continue
      fi
      name="$(basename "$entry")"
      if [ "$DRY_RUN" = true ]; then
        echo "Would remove dangling skill link: ${name}"
        pruned=$((pruned + 1))
      elif rm -f "$entry" 2>/dev/null; then
        print_info "Removed dangling skill link: ${name}"
        pruned=$((pruned + 1))
      else
        print_warning "Could not remove dangling skill link: ${entry}"
      fi
    done
  fi

  for skill_dir in "$skills_src"/*/; do
    [ -d "$skill_dir" ] || continue
    skill_dir="${skill_dir%/}"
    name="$(basename "$skill_dir")"
    entry="${skills_dst}/${name}"

    if [ -L "$entry" ]; then
      target="$(readlink "$entry" 2>/dev/null)" || target=""
      target_parent="$(dirname "$target")"
      owned=false
      if [ "$target_parent" = "$skills_src" ] || [ "$target_parent" = "$src_physical" ]; then
        owned=true
      fi
      if [ "$owned" = true ] && [ -e "$entry" ]; then
        ok=$((ok + 1))
      elif [ "$owned" = true ] && [ "$DRY_RUN" = true ]; then
        # Dangling and ours: the prune pass above would remove it in a real run.
        echo "Would link skill: ${name}"
        linked=$((linked + 1))
      else
        print_warning "Skill '${name}': ${entry} links to ${target:-<unreadable>}, not the aiteamforge copy — left unchanged"
        skipped=$((skipped + 1))
      fi
    elif [ -e "$entry" ]; then
      print_warning "Skill '${name}': ${entry} is a real file or directory — left unchanged (remove it to use the aiteamforge copy)"
      skipped=$((skipped + 1))
    elif [ "$DRY_RUN" = true ]; then
      echo "Would link skill: ${name}"
      linked=$((linked + 1))
    elif ln -s "$skill_dir" "$entry" 2>/dev/null; then
      print_info "Linked skill: ${name}"
      linked=$((linked + 1))
    else
      print_warning "Could not link skill '${name}' into ${skills_dst}"
      skipped=$((skipped + 1))
    fi
  done

  if [ "$DRY_RUN" = true ]; then
    echo "Skill links: ${linked} to add, ${pruned} to prune, ${ok} current, ${skipped} left unchanged"
  else
    print_success "Skill links: ${linked} added, ${pruned} pruned, ${ok} current, ${skipped} left unchanged"
  fi
  return 0
}

# Update skills
update_skills() {
  print_section "Updating Skills"

  local skills_source="${FRAMEWORK_DIR}/share/skills"
  local skills_target="${WORKING_DIR}/skills"

  if [ ! -d "$skills_source" ]; then
    print_warning "Skills not found in framework"
    return
  fi

  if [ ! -d "$skills_target" ]; then
    print_warning "Skills not installed in working directory"
    return
  fi

  # Check if skills are symlinked or copied
  if [ -L "$skills_target" ]; then
    # Symlinked - just verify link is correct
    local link_target
    link_target=$(readlink "$skills_target")

    if [ "$link_target" = "$skills_source" ]; then
      print_success "Skills symlink is correct"
    else
      print_warning "Skills symlink points to: ${link_target}"
      print_warning "Expected: ${skills_source}"

      if [ "$DRY_RUN" = false ]; then
        # XACA-0571: --non-interactive auto-accepts the symlink fix (default was 'y')
        if [ "$NON_INTERACTIVE" = true ] || prompt_yes_no "Fix symlink?" "y"; then
          rm "$skills_target"
          ln -s "$skills_source" "$skills_target"
          print_success "Symlink fixed"
        fi
      else
        echo "Would fix symlink"
      fi
    fi
  else
    # Copied - sync files
    print_info "Syncing skills..."

    if [ "$DRY_RUN" = false ]; then
      rsync -av --delete "${skills_source}/" "${skills_target}/"
      print_success "Skills updated"
    else
      echo "Would sync: ${skills_source}/ -> ${skills_target}/"
    fi
  fi

  # XACA-1740: link skills added since install; prune links to removed ones.
  _xaca1740_link_claude_skills
}

# Cleanup helper invoked by update_launchagents' RETURN trap.
# Removes any *.new tempfiles that survived an interrupt or early return.
# _upgrade_tmpfiles is populated by update_launchagents before each render.
_upgrade_tmpfiles=()
# shellcheck disable=SC2329  # called indirectly via trap; not a dead function
_cleanup_upgrade_tmpfiles() {
  local f
  for f in "${_upgrade_tmpfiles[@]}"; do
    rm -f "$f"
  done
}

# NOTE (XACA-0734): _render_launchagent_template used to live here. It now lives in
# libexec/lib/launchagents.sh (sourced at the top of this file) because `aiteamforge
# doctor --fix` needed the same renderer and would have become a FOURTH copy of this
# logic. The agent→template map and the mandatory/opt-out vocabulary moved with it.
# Add a new {{PLACEHOLDER}} in ONE place: the sed chain in lib/launchagents.sh.

# Update LaunchAgents
#
# XACA-0734 DECISION TABLE — what happens to each agent in the map:
#
#   plist on disk | in mandatory set | in optout sentinel | action
#   --------------|------------------|--------------------|--------------------------
#   present       | —                | —                  | refresh   (unchanged)
#   absent        | yes              | no                 | RENDER + LOAD  ← the fix
#   absent        | yes              | yes                | skip (respect recorded intent)
#   absent        | no               | —                  | skip (unchanged)
#
# The old code had a single `[ ! -f "$target" ] && continue` guard, which collapsed
# rows 2 and 3 into "skip" and thereby made every NET-NEW mandatory LaunchAgent
# permanently unreachable on every already-installed box. See lib/launchagents.sh
# for the full incident write-up (M1Pro could never auto-upgrade because it was
# missing the very agent that performs upgrades).
#
# Under --dry-run nothing is materialized; a would-be install prints "Would install".
#
# Row 2 (the materialize path — both --dry-run and real) always prints the
# opt-out escape hatch right after "Would install"/"Installing", via
# _xaca0734_print_optout_hint. That is the discoverability mechanism for row 3
# — there is deliberately NO new CLI subcommand for opting out; the sentinel is
# a plain user-editable file (see lib/launchagents.sh) and this is where a user
# learns it exists, at the exact moment it becomes relevant. Row 1 (routine
# refresh of an agent already installed) does NOT print the hint — that would
# be noise on every upgrade for agents nobody is trying to remove.
update_launchagents() {
  print_section "Updating LaunchAgents"

  # Allow tests to inject a sandbox path instead of the real LaunchAgents dir.
  local launchagents_dir="${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}"

  local updated=0
  # Reset module-level tempfile tracker; RETURN trap cleans up any survivors.
  _upgrade_tmpfiles=()
  trap '_cleanup_upgrade_tmpfiles' RETURN

  # XACA-0734 applicability gate. Some installs RECORD, at setup time, that they
  # deliberately have no LaunchAgents — cockpit boxes (LCARS/kanban live on a
  # remote host) and boxes where the user declined LCARS Kanban. Materializing
  # the mandatory set on those is not self-healing, it is vandalism: two of the
  # three agents point at ${WORKING_DIR}/lcars-ui and the kanban backup script,
  # which do not exist there, so they would become recurring FAILING launchd jobs.
  #
  # Computed ONCE, outside the loop: a closed gate is a property of the INSTALL,
  # not of any individual agent, so it is reported once rather than three times.
  # See _xaca0734_launchagents_applicable in lib/launchagents.sh for why the
  # markers are read rather than a sentinel written.
  local la_applicable=true
  if ! _xaca0734_launchagents_applicable; then
    la_applicable=false
    print_info "No mandatory LaunchAgents on this install — $(_xaca0734_launchagents_skip_reason)"
    print_info "Existing LaunchAgents (if any) are still refreshed; absent ones are left absent."
  fi

  # Agent→template pairs come from the shared map (lib/launchagents.sh) so
  # upgrade and doctor cannot drift apart. Order is the map's order.
  local entry
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue

    local agent="${entry%%:*}"
    local tmpl_subpath="${entry##*:}"
    local template="${FRAMEWORK_DIR}/share/templates/${tmpl_subpath}"
    local target="${launchagents_dir}/${agent}"
    local tmpfile="${target}.new"
    _upgrade_tmpfiles+=("$tmpfile")

    # is_new drives the messaging (Installing vs Updating) and the post-load
    # registration verification below. The render/diff/replace machinery is
    # shared between both paths.
    local is_new=false

    if [ ! -f "$target" ]; then
      # Absent plist. Absence is NOT intent — consult the recorded opt-out
      # sentinel instead of inferring from disk state (this is the whole point
      # of XACA-0734).
      if ! _xaca0734_is_mandatory "$agent"; then
        # Row 4: optional agent, never installed here → leave it alone.
        continue
      fi
      if [ "$la_applicable" = false ]; then
        # Row 2a (XACA-0734 review, BLOCKING 1): this install is RECORDED as
        # having no LaunchAgents at all (cockpit / kanban declined). The agent is
        # SUPPOSED to be absent. Reported once above the loop, so stay quiet here.
        continue
      fi
      if _xaca0734_is_opted_out "$agent"; then
        # Row 3: the user's own uninstall recorded this. Respect it.
        print_info "Skipping ${agent} — opted out ($(_xaca0734_optout_file))"
        continue
      fi
      # Row 2: mandatory, absent, no recorded opt-out → materialize it.
      is_new=true

      # Under --dry-run, short-circuit BEFORE any filesystem effect. There is
      # nothing to diff (the target does not exist — it would simply be created),
      # so skipping here means dry-run creates no tempfile and no LaunchAgents dir.
      if [ "$DRY_RUN" = true ]; then
        echo "Would install: ${agent}"
        _xaca0734_print_optout_hint "$agent"
        updated=$((updated + 1))
        continue
      fi

      mkdir -p "$launchagents_dir"
    fi

    # Template missing: report without aborting the whole upgrade run.
    if ! _render_launchagent_template "$template" "$tmpfile"; then
      continue
    fi

    # Diff rendered output against live target (not the raw template, which
    # always looks different due to {{VAR}} placeholders). A missing target
    # makes diff fail, which correctly routes a new agent into the write path.
    if ! diff -q "$tmpfile" "$target" &>/dev/null || [ "$FORCE" = true ]; then
      if [ "$is_new" = true ]; then
        print_info "Installing ${agent} (mandatory, was missing)..."
        _xaca0734_print_optout_hint "$agent"
      else
        print_info "Updating ${agent}..."
      fi

      if [ "$DRY_RUN" = false ]; then
        # Unload current agent (ignore failure — may not be loaded)
        _aitf_launchctl unload "$target" 2>/dev/null || true

        # Atomically replace with rendered version
        mv "$tmpfile" "$target"

        # Reload agent (ignore failure — may need user session context)
        _aitf_launchctl load "$target" 2>/dev/null || true

        if [ "$is_new" = true ]; then
          # XACA-0651-009 load-verify: `launchctl load` returns 0 even when the
          # job is REJECTED, so confirm registration rather than trust the exit
          # code. Only warn — a plist on disk that did not register is still an
          # improvement over no plist at all, and the next login will load it.
          local label="${agent%.plist}"
          if _xaca0734_launchctl_is_loaded "$label"; then
            print_success "Installed and loaded ${agent}"
          else
            print_warning "Installed ${agent} but it did not register — activate with: launchctl load ${target}"
          fi
        else
          print_success "Updated ${agent}"
        fi
        updated=$((updated + 1))
      else
        # Only reachable for an EXISTING target whose content changed — a
        # would-be install already short-circuited above with "Would install".
        echo "Would update: ${agent}"
        rm -f "$tmpfile"
        updated=$((updated + 1))
      fi
    else
      # No change — clean up tempfile, count as no-op
      rm -f "$tmpfile"
    fi
  done <<EOF
$(_xaca0734_launchagent_map)
EOF

  # XACA-0734 assert-present: verify every mandatory agent actually exists on
  # disk after the loop. Mirrors the XACA-0771 alias-file assert — a LOUD warning,
  # never fatal, because a still-missing plist here means the shipped TEMPLATE was
  # absent from this Cellar payload (the `_render_launchagent_template` failure
  # above only prints a warning and continues, which would otherwise pass silently).
  # Opted-out agents are expected to be missing and are not flagged.
  # Skipped under --dry-run, since nothing was actually materialized to check.
  #
  # Also skipped when the applicability gate is closed (XACA-0734 review): on a
  # cockpit / kanban-declined box every mandatory agent is missing BY DESIGN, and
  # warning three times per upgrade about the correct state is exactly the kind of
  # false alarm that teaches people to ignore warnings.
  if [ "$DRY_RUN" = false ] && [ "$la_applicable" = true ]; then
    local _mandatory_agent
    for _mandatory_agent in $(_xaca0734_mandatory_launchagent_basenames); do
      if _xaca0734_is_opted_out "$_mandatory_agent"; then
        continue
      fi
      if [ ! -f "${launchagents_dir}/${_mandatory_agent}" ]; then
        print_warning "Mandatory LaunchAgent still missing after upgrade: ${launchagents_dir}/${_mandatory_agent}"
      fi
    done
  fi

  if [ $updated -eq 0 ]; then
    print_success "All LaunchAgents up to date"
  elif [ "$DRY_RUN" = true ]; then
    print_success "Would update ${updated} LaunchAgent(s)"
  else
    print_success "Updated ${updated} LaunchAgent(s)"
  fi
}

# Ensure imgcat is present for agent-panel image rendering (XACA-0611).
#
# BUGFIX XACA-0611: the upgrade path never re-ensured ~/.iterm2/imgcat, so a
# machine upgraded to a newer tap still had blank agent-panel avatar/termlogo
# images if imgcat was missing. Same refresh-gap class as XACA-0608/0610.
#
# Non-fatal: a missing imgcat is operational noise, not a data hazard. We warn
# loudly but do NOT abort the upgrade. A non-zero ensure_imgcat return is consumed
# by the `if ensure_imgcat ...; then ... else ... fi` construct below, so it never
# trips `set -e`/`set -eo pipefail` (no `|| true` is needed on the call).
#
# NOTE: imgcat provisioning is NOT part of the update_runtime_helpers sweep
# (share/scripts/) or any other update_* sweep. The vendored asset lives under
# share/iterm2/ and is managed exclusively by ensure_imgcat.
update_imgcat() {
  print_section "Provisioning imgcat"

  if [ "$DRY_RUN" = true ]; then
    echo "Would ensure: ~/.iterm2/imgcat (via bundled share/iterm2/imgcat or network fallback)"
    return
  fi

  if ensure_imgcat "${FRAMEWORK_DIR}/share"; then
    print_success "imgcat provisioned — agent-panel images will render"
  else
    print_warning "imgcat provisioning failed — agent-panel avatar/termlogo images will NOT render until this is resolved."
    print_warning "Expected location: ~/.iterm2/imgcat"
    print_warning "Manual fix: copy imgcat from ${FRAMEWORK_DIR}/share/iterm2/imgcat or download from https://iterm2.com/utilities/imgcat"
  fi
}

# XACA-0730: $WORKING_DIR/share/aiteamforge-env.sh on the UPGRADE path.
#
# install_env_loader() (install-shell.sh) renders it, but only `aiteamforge
# setup` reaches that, so a changed template never reached an installed box:
# M1Pro kept a May copy without the XACA-0494 worktree-helpers block through
# ~10 upgrades. Same install-time-only class as XACA-1159 / XACA-1669.
#
# Predicate is CONTENT, not existence: render with the SAME shared renderer
# (lib/env-loader.sh, aitf_render_env_loader) into a temp and cmp it against
# the installed copy. absent -> install; differs -> verified backup
# (${target}.backup-<ts>, update_templates' convention) then atomic replace;
# identical -> untouched (no mtime churn). The file is fully framework-owned
# (no user-editable section), so a differing copy is stale by definition.
# Fail-soft but LOUD: every failure prints a warning and leaves the existing
# copy in place; the upgrade continues.
update_env_loader() {
  print_section "Updating environment loader (aiteamforge-env.sh)"

  local template="${FRAMEWORK_DIR}/share/templates/aiteamforge-env.sh"
  local target="${WORKING_DIR}/share/aiteamforge-env.sh"
  local target_dir="${WORKING_DIR}/share"

  if [ ! -f "$template" ]; then
    print_warning "Env loader template not found ($template) — ${target} NOT refreshed"
    return 0
  fi
  if [ -L "$target" ]; then
    print_warning "${target} is a symlink — left untouched (not refreshed)"
    return 0
  fi
  # XACA-0730-018: a non-regular path (e.g. a directory) reads as "absent" to
  # the [ -f ] checks below, and `mv -f tmp target` would then drop the temp
  # INSIDE it while reporting a false "Installed missing". Refuse instead.
  if [ -e "$target" ] && [ ! -f "$target" ]; then
    print_warning "${target} exists but is not a regular file — left untouched (not refreshed)"
    return 0
  fi

  # Dry run renders into TMPDIR so it never writes into the live tree; a real
  # run renders beside the target so the final mv is a same-filesystem rename.
  local tmp="" err=""
  if [ "$DRY_RUN" = true ] || [ ! -d "$target_dir" ]; then
    tmp="$(mktemp "${TMPDIR:-/tmp}/aitf-env-loader.XXXXXX")" || tmp=""
  else
    tmp="$(mktemp "${target}.XXXXXX")" || tmp=""
  fi
  if [ -z "$tmp" ]; then
    print_warning "Could not create a temp file to render the env loader — ${target} NOT refreshed"
    return 0
  fi

  if ! err="$(aitf_render_env_loader "$template" "$WORKING_DIR" "$tmp" 2>&1)"; then
    rm -f "$tmp"
    print_warning "Env loader render failed (${err:-unknown error}) — ${target} NOT refreshed"
    return 0
  fi

  local state="absent"
  if [ -f "$target" ]; then
    if cmp -s "$tmp" "$target"; then
      rm -f "$tmp"
      print_success "aiteamforge-env.sh already current"
      return 0
    fi
    state="stale"
  fi

  if [ "$DRY_RUN" = true ]; then
    rm -f "$tmp"
    if [ "$state" = "absent" ]; then
      echo "Would install: ${target} (missing)"
    else
      echo "Would refresh: ${target} (differs from the shipped template; a backup would be kept)"
    fi
    return 0
  fi

  if [ ! -d "$target_dir" ] && ! mkdir -p "$target_dir"; then
    rm -f "$tmp"
    print_warning "Could not create ${target_dir} — aiteamforge-env.sh NOT installed"
    return 0
  fi

  local backup=""
  if [ "$state" = "stale" ]; then
    backup="${target}.backup-$(date +%Y%m%d-%H%M%S)"
    if ! cp -p "$target" "$backup" || ! cmp -s "$target" "$backup"; then
      rm -f "$backup" "$tmp"
      print_warning "Could not create a verified backup of ${target} — stale copy left in place (NOT refreshed)"
      return 0
    fi
  fi

  # 755 matches install_env_loader (sed > target; chmod +x).
  if _aitf_install_rendered "$tmp" "$target" 755; then
    if [ "$state" = "absent" ]; then
      print_success "Installed missing aiteamforge-env.sh"
    else
      print_success "Refreshed stale aiteamforge-env.sh (previous copy: ${backup})"
    fi
  else
    rm -f "$tmp"
    if [ -n "$backup" ]; then rm -f "$backup"; fi
    print_warning "Could not install the rendered env loader at ${target} — existing copy (if any) left in place"
  fi
  return 0
}

# XACA-1865-008: back-fill default terminal routing roles + the coordinator
# seat onto every registered board that has NONE. Boards created before
# XACA-1865 (by the tap installer, kb-init-team or kb-freelance) carry no
# board.terminals.<t>.roles, so the release orchestrator has no worker seats on
# them (fleet audit 2026-11-17). Defaults come from the AGENT_ROLES_<t> /
# AGENT_COORDINATOR keys in share/teams/<team>.conf.
#
# ALL policy lives in terminal_roles.py (`backfill`): a board where ANY
# terminal already has a roles or coordinatorOnly key is left untouched (even
# a partial map is the operator's), keys are only ever ADDED, and each board is
# one flocked read-modify-write on <board>.lock. Never re-implement that here.
#
# WHICH terminal_roles.py: the Cellar copy (${FRAMEWORK_DIR}/share/kanban-hooks)
# first, then the working-dir copy update_kanban_hooks rsyncs from it. The Cellar
# copy is the same release as the ${FRAMEWORK_DIR}/share/teams templates it
# parses (a template key added in this release is understood by the parser
# shipped with it), and under --dry-run update_kanban_hooks has NOT synced the
# working-dir copy, so it may be absent or a release behind. The working-dir
# copy is only a fallback for a non-brew/dev layout without a share/ copy.
#
# Boards: ${AITEAMFORGE_CONFIG:-~/.aiteamforge/team-paths.json} `.teams.<id>
# .kanban_dir`/<id>-board.json, the same registry file every other step in
# this script reads (the CLI's --team-paths enumerates it; board-less teams are
# skipped there).
#
# Fail-soft: the upgrade runs `set -eo pipefail`, unattended, nightly. A
# missing python3 / terminal_roles.py / registry, or a non-zero exit (a bad
# board or template) is a warning and `return 0`; terminal_roles.py itself
# keeps going past a bad board, so one unreadable board never blocks the rest.
update_terminal_role_defaults() {
  print_section "Seeding Terminal Routing Roles"

  local teams_dir="${FRAMEWORK_DIR}/share/teams"
  local roles_py="" _cand
  for _cand in "${FRAMEWORK_DIR}/share/kanban-hooks/terminal_roles.py" \
               "${WORKING_DIR}/kanban-hooks/terminal_roles.py"; do
    if [ -f "$_cand" ]; then
      roles_py="$_cand"
      break
    fi
  done
  if [ -z "$roles_py" ]; then
    print_warning "terminal_roles.py not found (framework or working dir) — terminal routing roles not back-filled (XACA-1865)"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    print_warning "python3 not available — terminal routing roles not back-filled (XACA-1865)"
    return 0
  fi
  if [ ! -d "$teams_dir" ]; then
    print_warning "Team templates not found at ${teams_dir} — terminal routing roles not back-filled (XACA-1865)"
    return 0
  fi

  local reg="${AITEAMFORGE_CONFIG:-${HOME}/.aiteamforge/team-paths.json}"
  if [ ! -f "$reg" ]; then
    print_info "No team registry at ${reg} — no boards to back-fill"
    return 0
  fi

  local dry_flag=""
  if [ "$DRY_RUN" = true ]; then
    dry_flag="--dry-run"
  fi

  local out="" rc=0 line
  # shellcheck disable=SC2086  # dry_flag is empty or one fixed word
  out="$(python3 "$roles_py" backfill --teams-dir "$teams_dir" --team-paths "$reg" $dry_flag 2>&1)" || rc=$?

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "seeded "*) print_success "$line" ;;
      "would seed "*) echo "Would: ${line#would }" ;;
      "error "*) print_warning "$line" ;;
      *) print_info "$line" ;;
    esac
  done <<TREOF
$out
TREOF

  if [ "$rc" -ne 0 ]; then
    print_warning "Terminal role back-fill finished with errors (terminal_roles.py rc=${rc}); boards it could read were still processed. Check with: aiteamforge doctor --check terminal-routing"
  fi
  return 0
}

# Show changelog
show_changelog() {
  print_section "What's New"

  local changelog="${FRAMEWORK_DIR}/share/CHANGELOG.md"

  if [ ! -f "$changelog" ]; then
    print_info "No changelog available"
    return
  fi

  # Show recent changes (last 20 lines)
  print_info "Recent changes:"
  echo ""
  head -n 20 "$changelog"
  echo ""
  print_info "Full changelog: ${changelog}"
}

# Run upgrade
# XACA-1935: hand off to the NEW keg after this process upgraded brew.
#
# The formula's bin stub exports AITEAMFORGE_HOME="#{libexec}", the VERSIONED keg
# (/opt/homebrew/Cellar/aiteamforge/<old>/libexec). `brew upgrade` installs <new> and
# brew cleanup then deletes <old>, but this process still has FRAMEWORK_DIR (and every
# path derived from it) pointing at <old>. Before this fix every refresh step printed
# "not found" and skipped, and the run still said "upgraded successfully!" (seen on three
# fleet hosts during XACA-1688; only the cellar-watch LaunchAgent repaired them). The
# fix: re-run the same command from the new keg's own upgrade script, with the original
# argv. Re-resolving FRAMEWORK_DIR in place would not be enough: this script's own code
# is the OLD version and would refresh with old logic.
#
# The child gets AITEAMFORGE_BREW_UPGRADE_DONE=1 (brew already ran: do not run it again)
# and AITEAMFORGE_UPGRADE_REEXEC=1 (loop guard: never hand off twice). exec replaces
# this process, so the child's exit status is the run's.
#
# The new keg is located through `brew --prefix aiteamforge` (the unversioned opt link,
# which brew repoints) and resolved physically, so AITEAMFORGE_HOME has the same
# Cellar form the bin stub exports. Its VERSION must equal the version brew reports
# (minus a `_N` revision suffix): a mismatch means opt does not point at what brew just
# installed, and we refuse rather than run some other version. If the new keg cannot
# be found or checked, the run fails (exit 1) instead of refreshing from a keg that is
# gone or stale.
_upgrade_handoff_fail() {
  print_error "╔═══════════════════════════════════════════════════════════════╗"
  print_error "║            UPGRADE INCOMPLETE — WORKING DIR NOT REFRESHED      ║"
  print_error "╚═══════════════════════════════════════════════════════════════╝"
  print_error "Cannot hand off to the new aiteamforge after 'brew upgrade': $1"
  print_error "Homebrew upgraded the formula, but nothing in ${WORKING_DIR:-the working dir} was refreshed."
  print_error "Reason: new-keg-handoff-failed"
  echo ""
  print_error "Remediation (runs the new version's refresh):"
  echo "  AITEAMFORGE_BREW_UPGRADE_DONE=1 aiteamforge upgrade --non-interactive"
  echo "  aiteamforge doctor"
  exit 1
}

_reexec_new_keg_upgrade() {
  [ "$UPGRADE_BREW_RAN_IN_PROCESS" = true ] || return 0
  [ "$UPGRADE_BREW_FAILED" = true ] && return 0   # brew did not advance: the failure box reports it
  [ "$DRY_RUN" = true ] && return 0
  if [ "${AITEAMFORGE_UPGRADE_REEXEC:-}" = "1" ]; then
    print_warning "Already running as a hand-off from an older aiteamforge; not handing off again (XACA-1935 loop guard)"
    return 0
  fi

  local opt_dir="" new_home="" new_script="" new_version="" want_version=""
  opt_dir="$(brew --prefix aiteamforge 2>/dev/null || true)"
  if [ -z "$opt_dir" ] || [ ! -d "$opt_dir/libexec" ]; then
    _upgrade_handoff_fail "new keg not found ('brew --prefix aiteamforge' gave '${opt_dir}', no libexec/ there)"
  fi
  new_home="$(cd -P "$opt_dir/libexec" 2>/dev/null && pwd || true)"
  new_script="${new_home}/libexec/commands/aiteamforge-upgrade.sh"
  if [ -z "$new_home" ] || [ ! -f "$new_script" ]; then
    _upgrade_handoff_fail "new keg has no upgrade script (${new_script})"
  fi
  want_version="${UPGRADE_BREW_VERSION%%_*}"
  if [ -n "$want_version" ]; then
    new_version="$(tr -d '[:space:]' < "${new_home}/VERSION" 2>/dev/null || true)"
    if [ "$new_version" != "$want_version" ]; then
      _upgrade_handoff_fail "new keg ${new_home} is version '${new_version:-unknown}', but brew reports ${UPGRADE_BREW_VERSION}"
    fi
  fi

  print_info "Handing off to the new aiteamforge (${want_version:-unknown}): ${new_script}"
  print_info "(this process runs from ${LIBEXEC_DIR}, which brew may have removed)"
  echo ""
  exec env AITEAMFORGE_HOME="$new_home" \
    AITEAMFORGE_BREW_UPGRADE_DONE=1 \
    AITEAMFORGE_UPGRADE_REEXEC=1 \
    "${BASH:-/bin/bash}" "$new_script" ${_UPGRADE_ORIG_ARGS[@]+"${_UPGRADE_ORIG_ARGS[@]}"}
}

# XACA-1935: fail loud when the framework dir is gone. Every refresh step reads from
# FRAMEWORK_DIR and only WARNS ("not found") when its source is missing, so a missing
# FRAMEWORK_DIR used to produce a run that refreshed nothing and still exited 0. This is
# the backstop for any path the hand-off above does not cover (a caller that upgraded
# brew itself but invoked the OLD keg's script, a hand-off child whose keg vanished, a
# stale AITEAMFORGE_HOME). Two roots are checked: FRAMEWORK_DIR (every share/ source) and
# LIBEXEC_DIR/installers (this script's own keg; the installers the refresh calls). It checks
# the directory, not FRAMEWORK_DIR/share, on purpose: a removed keg removes the whole
# directory, and the upgrade test suites run against a deliberately empty framework dir.
# Skipped under --dry-run, which changes nothing.
_assert_framework_present() {
  [ "$DRY_RUN" = true ] && return 0
  local missing=""
  [ -d "$FRAMEWORK_DIR" ] || missing="${FRAMEWORK_DIR}"
  [ -d "${LIBEXEC_DIR}/installers" ] || missing="${missing:+${missing}, }${LIBEXEC_DIR}/installers"
  [ -z "$missing" ] && return 0
  print_error "╔═══════════════════════════════════════════════════════════════╗"
  print_error "║            UPGRADE FAILED — FRAMEWORK DIRECTORY MISSING        ║"
  print_error "╚═══════════════════════════════════════════════════════════════╝"
  print_error "Framework directory not found: ${missing}"
  print_error "Nothing can be refreshed from it. A 'brew upgrade' probably removed this keg"
  print_error "after this command started (AITEAMFORGE_HOME=${AITEAMFORGE_HOME:-<unset>})."
  print_error "Reason: framework-dir-missing"
  echo ""
  print_error "Remediation (a fresh shell picks up the current keg):"
  echo "  AITEAMFORGE_BREW_UPGRADE_DONE=1 aiteamforge upgrade --non-interactive"
  echo "  aiteamforge doctor"
  exit 1
}

check_brew_updates
_reexec_new_keg_upgrade
_assert_framework_present
update_templates
update_lcars
update_kanban_hooks
update_knowledge_repo
update_knowledge_sync
update_aux_scripts
update_personas_manifest
update_plugins_manifest
update_team_scripts
# XACA-1215-005c: regenerate per-agent startup scripts (SESSION_DIRECTORY
# fix) on already-provisioned teams — see update_generated_agent_scripts'
# own header comment for the full rationale. Wired next to update_team_scripts
# (same "refresh what a prior install already rendered" family of step).
# Deliberately BEFORE update_mandatory_teams/update_connect_scripts below:
# unlike update_connect_scripts' registry scan, this step tolerates a team
# having no team-paths.json entry yet (falls back to the conf's own
# TEAM_WORKING_DIR, already correct post-XACA-1215-003) — so it does not
# need to wait for update_mandatory_teams to have registered anything first.
update_generated_agent_scripts
# XACA-1070 (subitems 004-006): backfill mandatory-fleet teams onto this
# already-installed machine. Deliberately sequenced BEFORE update_connect_scripts
# — a newly-provisioned mandatory team's team-paths.json entry (written by
# install-team.sh's persist step inside update_mandatory_teams) must exist
# before update_connect_scripts' "Source (c)" registry scan runs, so a
# brand-new team's connect/disconnect scripts get picked up in this SAME
# upgrade pass rather than lagging one run behind. See update_mandatory_teams'
# own header comment for the full rationale (why it does not call
# atf_team_provisioned(), why it doesn't render connect scripts itself).
update_mandatory_teams
# XACA-1865-008: back-fill default terminal routing roles onto role-less boards.
# Must run AFTER update_kanban_hooks (the working-dir terminal_roles.py fallback
# is synced there) and AFTER update_mandatory_teams (a team it backfills gets its
# board and team-paths.json entry there, and should be seeded in this SAME pass).
# See update_terminal_role_defaults' own header comment.
update_terminal_role_defaults
update_connect_scripts
update_runtime_helpers
update_msg_client_deps
provision_msg_routing
update_msg_relay_reporter
provision_host_ready_config
update_template_dirs
update_ttyd_bridge
# XACA-1916: refresh ~/aiteamforge/docs. After the ttyd pair, which must stay adjacent.
update_docs
update_imgcat
update_shell_helpers
update_env_loader
# XACA-1918: before update_team_personas, so its orphan count reflects the prune.
prune_retired_persona_files
update_team_personas
# XACA-1296-020: refreshes PROMPT_REFRESH_TEAMS' (spacedock-only)
# scripts/prompts/*.txt content on an already-installed team. Sequenced
# immediately after update_team_personas since both refresh the same
# share/personas/<team>/ source tree, but it does not participate in the
# XACA-0931 S2->S3 deploy ordering below (deploy_team_personas_to_projects /
# deploy_flat_team_personas only push personas/agents content, never prompts)
# so it does not need to sit between them.
update_team_prompts
# XACA-0931-002: MUST run immediately after update_team_personas, not before
# update_claude_hooks arbitrarily moved — ordering is a correctness
# requirement (XACA-0931-001 §3.6). After update_aux_scripts (already
# satisfied — it owns deploy-worktree-personas.sh, the tool this step
# invokes) and after update_team_personas (the SOURCE must be fresh before
# it is deployed, or this step pushes the previous release's content over a
# currently-correct deployed copy — measured regression on darren-m4-mini's
# `medical` target, XACA-0931 field evidence §3).
# XACA-1216: deploy_flat_team_personas is bound by the SAME ordering rule
# (fresh S2 first) and follows directly — non-git flat-dir working dirs
# (spacedock) that the project-root step above cannot reach.
deploy_team_personas_to_projects
deploy_flat_team_personas
# XACA-1221: refresh team logos/avatars on already-provisioned teams. Must run
# after update_mandatory_teams (a backfilled team's dir has to exist first —
# this step is refresh-only and never materializes a team) and must not sit
# between update_team_personas and deploy_team_personas_to_projects, which the
# XACA-0931 ordering rule binds together. See update_team_image_assets' own
# header comment for the full rationale.
update_team_image_assets
update_claude_hooks
update_global_claude_md
update_tmux_conf
update_statusline
update_claude_settings
update_claude_mods
update_skills
update_launchagents
# XACA-0763-005: tear down the retired com.aiteamforge.lcars-runatload agent
# on any machine that still has it loaded from before the retirement. See
# remove_legacy_lcars_runatload_agent's header comment in libexec/lib/common.sh.
remove_legacy_lcars_runatload_agent "${LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}" "$DRY_RUN"

# XACA-0578: Stamp the installed version so `aiteamforge doctor` can detect
# Cellar-vs-working-dir drift if a user runs `brew upgrade aiteamforge` without
# chaining `aiteamforge upgrade --non-interactive`. The cellar-watch LaunchAgent
# normally handles this automatically, but the stamp is the diagnostic backstop.
# Skipped under --dry-run (stamp is a side-effect, not a preview).
#
# XACA-0702: the stamp must reflect the ACTUAL installed state, not blindly the
# framework VERSION. When brew is the install method, stamp the real
# `brew list --versions` token (UPGRADE_BREW_VERSION captured in check_brew_updates)
# — otherwise a no-op/refused brew upgrade would still stamp the NEW framework
# version, fooling `aiteamforge doctor`/`status` drift detection into thinking the
# box advanced when it is still on the old version. Only when brew is NOT the
# install method do we fall back to copying the framework VERSION file.
if [ "$DRY_RUN" = false ]; then
  if [ "$UPGRADE_VIA_BREW" = true ] && [ -n "$UPGRADE_BREW_VERSION" ] && [ -d "$WORKING_DIR" ]; then
    # Brew install method: stamp the real installed brew version.
    if aitf_write_installed_version "$WORKING_DIR" "$UPGRADE_BREW_VERSION"; then
      print_info "Stamped working-dir version (brew): ${UPGRADE_BREW_VERSION}"
    fi
  else
    # Non-brew install method (or brew version unknown): fall back to the framework
    # VERSION file, preserving the original XACA-0578 behaviour.
    _stamp_version_file=""
    for _stamp_candidate in "${FRAMEWORK_DIR}/../VERSION" "${FRAMEWORK_DIR}/VERSION" "${LIBEXEC_DIR}/../VERSION"; do
      if [ -f "$_stamp_candidate" ]; then
        _stamp_version_file="$_stamp_candidate"
        break
      fi
    done
    if [ -n "$_stamp_version_file" ] && [ -d "$WORKING_DIR" ]; then
      if aitf_write_installed_version "$WORKING_DIR" "$(cat "$_stamp_version_file" 2>/dev/null)"; then
        print_info "Stamped working-dir version: $(tr -d '[:space:]' < "$WORKING_DIR/.installed-version")"
      fi
    fi
    unset _stamp_version_file _stamp_candidate
  fi
fi

# Show changelog (only if not dry run)
if [ "$DRY_RUN" = false ]; then
  show_changelog
fi

# XACA-1624-004: SURFACE-ONLY report of the Claude Code L1 managed policy in the end summary.
# The policy is root-owned, so this NEVER runs sudo, NEVER runs `managed-policy --install` and
# never prompts, TTY or not (auto-upgrade runs non-interactively). It reads the status through the
# shared libexec/lib/managed-policy-status.sh (same guards and verdicts as both doctors: skipped
# on the dev machine and for staged/sandbox CLAUDE_CONFIG_DIR) and prints the exact command for a
# human to run. Always returns 0 and never changes the exit status: the status read runs in a
# command substitution guarded with `|| true`, so `set -eo pipefail` cannot abort the upgrade.
surface_managed_policy_status() {
  if [ "$_UPGRADE_MANAGED_POLICY_LIB_OK" != true ]; then
    print_warning "Claude Code managed policy: cannot determine status (managed-policy-status.sh not available)"
    return 0
  fi
  atf_mp_evaluate "${WORKING_DIR:-${AITEAMFORGE_DIR:-$HOME/aiteamforge}}" || true
  case "${ATF_MP_VERDICT:-}" in
    SKIP) print_info "$ATF_MP_SUMMARY" ;;
    OK) print_success "$ATF_MP_SUMMARY" ;;
    *)
      print_warning "$ATF_MP_SUMMARY"
      printf '%s\n' "$ATF_MP_HINT" | sed 's/^/    /' || true
      ;;
  esac
  return 0
}

# XACA-1874: list team tmux panes whose shells still run the PRE-UPGRADE
# kanban-helpers.sh. A shell keeps the functions it sourced, so after an upgrade
# every open team pane runs old kb-* code until it is reloaded.
#
# Stamp contract (written by kanban-helpers.sh at source time, pid-guarded):
#   pane option @kb_helpers_id   = v1:<mtime-epoch>:<size-bytes>
#   pane option @kb_helpers_path = the path that shell sourced
# Classes: STALE   = stamp present, path resolves to the installed file, id differs.
#          PRE-FIX = no stamp and session_created < the installed file's mtime
#                    (a shell from before XACA-1874 cannot self-detect).
#          Anything else is current and NOT listed.
#
# READ-ONLY and rc-neutral: only list-panes probes, never kill-* or typed input
# (USER DECISION 3: plain instructions, no copy-paste tmux one-liners). Every probe
# is bounded so a dead or wedged socket cannot hang a nightly upgrade. bash 3.2.
# Sockets: every socket in ${TMUX_TMPDIR:-/tmp}/tmux-<uid>/ (which is where the
# default socket lives too), addressed with -S so $TMUX never redirects a probe.
# Team list: the same sources as update_connect_scripts (*-connect.sh instance ids
# plus .aiteamforge-config .teams[]), matched as a "<team>-" session-name prefix;
# "<team>-lcars" sessions are servers, not helper shells, and are skipped.
_rsts_bounded() { # <timeout-seconds> <command...>: stdout of command, killed after timeout
  local _t="$1" _tmp _cpid _wpid _rc
  shift
  _tmp=$(mktemp "${TMPDIR:-/tmp}/aitf-tmux-probe.XXXXXX" 2>/dev/null) || return 1
  "$@" >"$_tmp" 2>/dev/null &
  _cpid=$!
  # The watchdog traps TERM to take its own sleep down with it (no orphaned sleep).
  ( _s=""; trap '[ -n "$_s" ] && kill "$_s" 2>/dev/null; exit 0' TERM
    sleep "$_t" & _s=$!; wait "$_s"; kill -KILL "$_cpid" 2>/dev/null ) >/dev/null 2>&1 &
  _wpid=$!
  wait "$_cpid" 2>/dev/null
  _rc=$?
  kill -TERM "$_wpid" 2>/dev/null
  wait "$_wpid" 2>/dev/null
  cat "$_tmp" 2>/dev/null
  rm -f "$_tmp" 2>/dev/null
  return "$_rc"
}

_rsts_resolve() { # <path>: physical path with every symlink resolved (bash 3.2, no realpath)
  local _p="$1" _d _l _n=0
  while [ -L "$_p" ] && [ "$_n" -lt 20 ]; do
    _l=$(readlink "$_p" 2>/dev/null) || break
    case "$_l" in /*) _p="$_l" ;; *) _p="$(dirname "$_p")/$_l" ;; esac
    _n=$((_n + 1))
  done
  _d=$(cd -P "$(dirname "$_p")" 2>/dev/null && pwd -P) || { printf '%s\n' "$_p"; return 0; }
  printf '%s/%s\n' "$_d" "$(basename "$_p")"
}

report_stale_team_sessions() {
  local _file="${WORKING_DIR}/kanban-helpers.sh"
  [ -f "$_file" ] || return 0
  command -v tmux >/dev/null 2>&1 || return 0
  local _stat _mtime _new_id _real _sockdir _sock _teams="" _f _t _line _hits=""
  local _sess _created _pane _cmd _sid _spath _class _why _fix _match
  # GNU first: GNU `stat -f` means --file-system and prints junk before failing.
  _stat=$(stat -L -c '%Y:%s' "$_file" 2>/dev/null) || _stat=$(stat -L -f '%m:%z' "$_file" 2>/dev/null) || return 0
  case "$_stat" in [0-9]*:[0-9]*) ;; *) return 0 ;; esac
  _mtime="${_stat%%:*}"
  _new_id="v1:${_stat}"
  _real=$(_rsts_resolve "$_file")

  for _f in "${WORKING_DIR}"/*-connect.sh; do
    [ -f "$_f" ] || continue
    _t=$(basename "$_f"); _t="${_t%-connect.sh}"
    [ -n "$_t" ] && _teams="${_teams} ${_t}"
  done
  if [ -f "${WORKING_DIR}/.aiteamforge-config" ] && command -v python3 >/dev/null 2>&1; then
    _teams="${_teams} $(python3 -c 'import json,sys
try:
    print(" ".join(str(t) for t in (json.load(open(sys.argv[1])).get("teams") or [])))
except Exception:
    pass' "${WORKING_DIR}/.aiteamforge-config" 2>/dev/null || true)"
  fi
  [ -n "${_teams// /}" ] || return 0

  _sockdir="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
  for _sock in "$_sockdir"/*; do
    [ -S "$_sock" ] || continue
    while IFS='|' read -r _sess _created _pane _cmd _sid _spath; do
      [ -n "$_sess" ] || continue
      case "$_sess" in *-lcars) continue ;; esac
      _match=false
      for _t in $_teams; do
        case "$_sess" in "${_t}-"?*) _match=true; break ;; esac
      done
      [ "$_match" = true ] || continue
      if [ -n "$_sid" ]; then
        [ -n "$_spath" ] && [ "$(_rsts_resolve "$_spath")" != "$_real" ] && continue
        [ "$_sid" = "$_new_id" ] && continue
        _class="STALE"; _why="loaded ${_sid}, installed ${_new_id}"
        case "$_cmd" in
          claude*) _fix="exit claude, run kb-reload, then relaunch claude" ;;
          *) _fix="in that pane run: kb-reload" ;;
        esac
      else
        case "$_created" in ''|*[!0-9]*) continue ;; esac
        [ "$_created" -lt "$_mtime" ] || continue
        _class="PRE-FIX"; _why="no helpers stamp; session predates the installed helpers"
        _fix="in that pane run: source ${_file}   (or restart the team session)"
        case "$_cmd" in claude*) _fix="exit claude, run: source ${_file}, then relaunch claude (or restart the team session)" ;; esac
      fi
      _hits="${_hits}  ${_sess} pane ${_pane} [$(basename "$_sock")] (${_cmd:-?}): ${_class} -- ${_why}"$'\n'"      -> ${_fix}"$'\n'
    done <<EOF
$(_rsts_bounded 2 tmux -S "$_sock" list-panes -a -F '#{session_name}|#{session_created}|#{window_index}.#{pane_index}|#{pane_current_command}|#{@kb_helpers_id}|#{@kb_helpers_path}' 2>/dev/null || true)
EOF
  done

  [ -n "$_hits" ] || return 0
  echo ""
  if [ "$DRY_RUN" = true ]; then
    print_warning "Team sessions running pre-upgrade helpers (would be stale):"
  else
    print_warning "Team sessions running pre-upgrade helpers:"
  fi
  printf '%s' "$_hits"
  return 0
}

# Summary
print_section "Upgrade Complete"

if [ "$DRY_RUN" = true ]; then
  print_info "Dry run complete - no changes made"
  report_stale_team_sessions || true
  echo ""
  print_info "Run without --dry-run to apply changes"
elif [ "$UPGRADE_BREW_FAILED" = true ]; then
  # XACA-0702: the brew step never advanced (untrusted/refused tap, or a no-op
  # upgrade). The component sweeps above only refreshed files FROM the Cellar — if
  # the Cellar itself is on the old version, nothing actually changed. Report a
  # LOUD, boxed failure with the exact remediation and exit non-zero so callers
  # (auto-upgrade LaunchAgent, CI, a human) are not fooled by a false success.
  print_error "╔═══════════════════════════════════════════════════════════════╗"
  print_error "║                  UPGRADE FAILED — NOT UPGRADED                 ║"
  print_error "╚═══════════════════════════════════════════════════════════════╝"
  print_error "Homebrew did NOT advance the aiteamforge formula."
  print_error "This box is STILL on the OLD version: ${CURRENT_VERSION:-unknown}"
  echo ""
  # XACA-1781: name the ACTUAL reason. The old text blamed an UNTRUSTED tap for every
  # failure; that is true only for tap-refused (which tap_load_refused() detects).
  # "UNTRUSTED" / `brew trust` therefore appear ONLY in the tap-refused arm.
  _upgrade_reason="${UPGRADE_BREW_FAILED_REASON:-unknown}"
  case "$_upgrade_reason" in
    tap-refused|caller-upgrade-did-not-advance|brew-upgrade-did-not-advance|brew-upgrade-exit-nonzero) ;;
    *) _upgrade_reason="unknown" ;;
  esac
  print_error "Reason: ${_upgrade_reason}"
  case "$_upgrade_reason" in
    tap-refused)
      print_error "Cause: the tap is UNTRUSTED on a trust-gated Homebrew, so Homebrew refuses to load the formula."
      echo ""
      print_error "Remediation:"
      echo "  brew trust --tap $(_aitf_tap_name)"
      echo "  brew upgrade aiteamforge"
      echo "  aiteamforge upgrade"
      ;;
    caller-upgrade-did-not-advance)
      print_error "Cause: the caller set AITEAMFORGE_BREW_UPGRADE_DONE=1 (the auto-upgrade or cellar-watch job: brew already ran), but the formula is still outdated."
      echo ""
      print_error "Remediation:"
      echo "  brew update"
      echo "  brew info aiteamforge"
      echo "  brew list --pinned"
      echo "  brew upgrade aiteamforge"
      echo "  aiteamforge upgrade"
      ;;
    brew-upgrade-did-not-advance)
      print_error "Cause: 'brew upgrade aiteamforge' ran but the installed version did not advance."
      echo ""
      print_error "Remediation:"
      echo "  brew update"
      echo "  brew info aiteamforge"
      echo "  brew list --pinned"
      echo "  brew upgrade aiteamforge"
      echo "  aiteamforge upgrade"
      ;;
    brew-upgrade-exit-nonzero)
      print_error "Cause: 'brew upgrade aiteamforge' exited non-zero."
      echo ""
      print_error "Remediation:"
      echo "  Re-run 'brew upgrade aiteamforge' and read its output, then:"
      echo "  aiteamforge upgrade"
      ;;
    *)
      print_error "Cause: Homebrew did not advance the formula (reason not recorded)."
      echo ""
      print_error "Remediation:"
      echo "  brew update"
      echo "  brew upgrade aiteamforge"
      echo "  aiteamforge upgrade"
      ;;
  esac
  echo ""
  print_error "Then re-run the health check: aiteamforge doctor"
  exit 1
else
  # XACA-0931-002: deferred persona-deploy warning. Per §3.7's ruling this
  # must NOT change the exit status (that would recreate XACA-1028's cascade
  # in the opposite direction) — it exists purely so a nightly LaunchAgent
  # log cannot read an unqualified SUCCESS over a failed/uninspectable
  # persona deploy target.
  if [ "$UPGRADE_PERSONA_DEPLOY_HAD_WARNINGS" = true ]; then
    print_warning "Completed with warnings: ${UPGRADE_PERSONA_DEPLOY_WARNING_SUMMARY}"
    print_warning "See the 'Deploying Personas to Project Directories' and 'Deploying Personas to Flat Team Working Directories' sections above for detail."
  fi
  surface_managed_policy_status || true
  print_success "Dev-team has been upgraded successfully!"
  report_stale_team_sessions || true
  echo ""
  print_info "Next steps:"
  echo "  • Reload your shell: source ~/.zshrc"
  echo "  • Reload kb-* helpers in each open team pane: kb-reload (a pane running claude: exit claude, kb-reload, relaunch)"
  echo "  • Restart services: aiteamforge restart"
  echo "  • Run health check: aiteamforge doctor"
fi

exit 0
